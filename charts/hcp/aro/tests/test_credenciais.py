"""Credenciais: ExternalSecret do cluster, ClusterSecretStore do ESO e script do Key Vault."""
import os
import subprocess
import tempfile
import unittest

import yaml

from helpers import FIXTURES, RAIZ, render

AQUI = os.path.dirname(os.path.abspath(__file__))
STUBS = os.path.join(AQUI, "stubs")
ESO = os.path.join(RAIZ, "plataforma", "operadores", "eso")
SCRIPT = os.path.join(RAIZ, "bootstrap", "0-hub", "scripts", "keyvault-plataforma.sh")
VALIDO = os.path.join(FIXTURES, "valido.yaml")


def helm_eso(*sets):
    cmd = ["helm", "template", "eso", ESO, "--set", "operator.channel=stable-v1"]
    for s in sets:
        cmd += ["--set", s]
    r = subprocess.run(cmd, capture_output=True, text=True)
    if r.returncode != 0:
        raise AssertionError("helm template do eso falhou:\n" + r.stderr)
    return [d for d in yaml.safe_load_all(r.stdout) if d]


class TestCredenciais(unittest.TestCase):
    def test_externalsecret(self):
        docs = [d for d in render(VALIDO) if d["kind"] == "ExternalSecret"]
        self.assertEqual(len(docs), 1)
        es = docs[0]
        self.assertEqual(es["apiVersion"], "external-secrets.io/v1")
        self.assertEqual(es["metadata"]["namespace"], "teste-aro")
        self.assertEqual(es["metadata"]["annotations"]["argocd.argoproj.io/sync-wave"], "5")
        self.assertEqual(es["spec"]["secretStoreRef"],
                         {"name": "azure-kv-plataforma", "kind": "ClusterSecretStore"})
        self.assertEqual(es["spec"]["target"]["name"], "azure-sp")
        campos = {d["secretKey"]: d["remoteRef"] for d in es["spec"]["data"]}
        esperado = {"AZURE_TENANT_ID": "tenantId", "AZURE_SUBSCRIPTION_ID": "subscriptionId",
                    "AZURE_CLIENT_ID": "clientId", "AZURE_CLIENT_SECRET": "clientSecret"}
        self.assertEqual({k: v["property"] for k, v in campos.items()}, esperado)
        for ref in campos.values():
            self.assertEqual(ref["key"], "sp-plataforma")

    def test_externalsecret_usa_store_do_values(self):
        docs = render(VALIDO, "azure.keyVaultStore=outro-store")
        es = [d for d in docs if d["kind"] == "ExternalSecret"][0]
        self.assertEqual(es["spec"]["secretStoreRef"]["name"], "outro-store")

    def test_clustersecretstore_restrito(self):
        docs = helm_eso("clusterSecretStore.azureKv.enabled=true",
                        "clusterSecretStore.azureKv.vaultUrl=https://kv-x.vault.azure.net",
                        "clusterSecretStore.azureKv.tenantId=22222222-2222-2222-2222-222222222222")
        css = [d for d in docs if d["kind"] == "ClusterSecretStore"]
        self.assertEqual(len(css), 1)
        css = css[0]
        self.assertEqual(css["metadata"]["name"], "azure-kv-plataforma")
        self.assertEqual(css["spec"]["conditions"][0]["namespaceSelector"]["matchLabels"],
                         {"hcp.gitops/cluster": "true"})
        az = css["spec"]["provider"]["azurekv"]
        self.assertEqual(az["authType"], "ServicePrincipal")
        self.assertEqual(az["vaultUrl"], "https://kv-x.vault.azure.net")
        self.assertEqual(az["authSecretRef"]["clientId"]["key"], "clientId")
        self.assertEqual(az["authSecretRef"]["clientSecret"]["key"], "clientSecret")
        self.assertTrue(az["authSecretRef"]["clientSecret"]["namespace"])

    def test_clustersecretstore_desligado_nao_renderiza(self):
        docs = helm_eso("clusterSecretStore.azureKv.enabled=false")
        self.assertEqual([d for d in docs if d["kind"] == "ClusterSecretStore"], [])

    def test_values_do_eso_sem_placeholder(self):
        # ligado no values real: vaultUrl e tenantId já preenchidos, nada entre <...>
        docs = helm_eso()
        css = [d for d in docs if d["kind"] == "ClusterSecretStore"]
        self.assertEqual(len(css), 1)
        az = css[0]["spec"]["provider"]["azurekv"]
        self.assertNotIn("<", az["vaultUrl"] + az["tenantId"])

    def test_catalogo_liga_eso(self):
        r = subprocess.run(["helm", "template", "plataforma-raiz",
                            os.path.join(RAIZ, "plataforma", "catalogo")],
                           capture_output=True, text=True)
        self.assertEqual(r.returncode, 0, r.stderr)
        nomes = [d["metadata"]["name"] for d in yaml.safe_load_all(r.stdout)
                 if d and d.get("kind") == "Application"]
        self.assertIn("hub-eso", nomes)


class TestKeyvaultScript(unittest.TestCase):
    def test_sintaxe(self):
        subprocess.run(["bash", "-n", SCRIPT], check=True)

    def test_dry_run(self):
        with tempfile.TemporaryDirectory() as tmp:
            log = os.path.join(tmp, "az.log")
            env = dict(os.environ, PATH=STUBS + ":" + os.environ["PATH"], STUB_LOG=log,
                       STUB_MISSING="1", AZ_AUTO_UPDATE="false", AZ_VENV=os.path.join(tmp, "novenv"))
            r = subprocess.run(
                ["bash", SCRIPT, "-n", "kv-plat", "-g", "rg-plat", "-l", "canadacentral",
                 "--eso-sp", "aaaa-eso", "--sp", "bbbb-sp1", "--sp", "cccc-sp2", "--dry-run"],
                capture_output=True, text=True, env=env, cwd=RAIZ)
            self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
            with open(log) as f:
                chamadas = f.read()
            self.assertNotIn(" create", chamadas)
            self.assertNotIn("role assignment create", chamadas)
            planejadas = [l for l in r.stdout.splitlines() if "[dry-run] az role assignment create" in l]
            self.assertEqual(len(planejadas), 3, r.stdout)
            self.assertEqual(sum("Key Vault Secrets User" in l for l in planejadas), 1)
            self.assertEqual(sum("Key Vault Secrets Officer" in l for l in planejadas), 2)
            self.assertTrue(all("--assignee-principal-type ServicePrincipal" in l for l in planejadas))
            self.assertIn("--enable-rbac-authorization true", r.stdout)

    def _dry(self, *extra):
        with tempfile.TemporaryDirectory() as tmp:
            env = dict(os.environ, PATH=STUBS + ":" + os.environ["PATH"], STUB_MISSING="1",
                       AZ_AUTO_UPDATE="false", AZ_VENV=os.path.join(tmp, "novenv"))
            r = subprocess.run(["bash", SCRIPT, "-n", "kv-plat", "-g", "rg-plat", "-l", "canadacentral",
                                "--eso-sp", "aaaa-eso", "--dry-run", *extra],
                               capture_output=True, text=True, env=env, cwd=RAIZ)
        self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
        return r.stdout

    def test_purge_protection_desligada_por_padrao(self):
        saida = self._dry()
        criar = [l for l in saida.splitlines() if "[dry-run] az keyvault create" in l]
        self.assertEqual(len(criar), 1)
        self.assertNotIn("purge-protection", saida)

    def test_purge_protection_opt_in(self):
        saida = self._dry("--purge-protection")
        criar = [l for l in saida.splitlines() if "[dry-run] az keyvault create" in l]
        self.assertIn("--enable-purge-protection true", criar[0])
        self.assertIn("purge protection", saida)

    def test_exige_eso_sp(self):
        r = subprocess.run(["bash", SCRIPT, "-n", "kv", "-g", "rg", "-l", "x", "--dry-run"],
                           capture_output=True, text=True, cwd=RAIZ,
                           env=dict(os.environ, PATH=STUBS + ":" + os.environ["PATH"],
                                    AZ_AUTO_UPDATE="false"))
        self.assertNotEqual(r.returncode, 0)


if __name__ == "__main__":
    unittest.main()
