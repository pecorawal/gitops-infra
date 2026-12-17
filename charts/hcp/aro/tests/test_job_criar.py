"""Testes do Job criar: job-criar.sh (tenant, segredo no log, SP) e render do Job."""
import os
import shutil
import subprocess
import tempfile
import unittest

from helpers import render
from test_scripts import ENV_BASE, FILES, STUBS, escreve_env

VALIDO = os.path.join(os.path.dirname(os.path.abspath(__file__)), "fixtures", "valido.yaml")
SEGREDO = "s3gr3d0-teste"


class TestJobCriarScript(unittest.TestCase):
    def _roda(self, tmp, script="job-criar.sh", args=(), **extra):
        copia = os.path.join(tmp, "files")
        shutil.copytree(FILES, copia)
        env_file = os.path.join(tmp, "aro-hcp.env")
        escreve_env(env_file, ENV_BASE)
        saida = os.path.join(tmp, "saida")
        os.makedirs(saida)
        env = {
            "PATH": f"{STUBS}:{os.environ['PATH']}", "HOME": tmp, "AZ_AUTO_UPDATE": "false",
            "ARO_HCP_ENV": env_file, "ARO_HCP_SAIDA_DIR": saida,
            "ARO_HCP_LIB": os.path.join(copia, "lib-az.sh"),
            "STUB_LOG": os.path.join(tmp, "az.log"),
            "AZURE_TENANT_ID": "t-hub", "PLATAFORMA_TENANT_ID": "t-hub",
            "AZURE_SUBSCRIPTION_ID": "sub-1", "AZURE_CLIENT_ID": "client-id-stub",
            "AZURE_CLIENT_SECRET": SEGREDO,
        }
        env.update(extra)
        return subprocess.run(["bash", os.path.join(copia, script), *args], cwd=tmp, env=env,
                              capture_output=True, text=True)

    def _log(self, tmp):
        caminho = os.path.join(tmp, "az.log")
        if not os.path.exists(caminho):
            return ""
        with open(caminho) as f:
            return f.read()

    def test_tenant_diferente_recusado(self):
        with tempfile.TemporaryDirectory() as tmp:
            r = self._roda(tmp, AZURE_TENANT_ID="t-outro")
            self.assertEqual(r.returncode, 2, r.stderr)
            self.assertIn("credencial de outro tenant", r.stderr)
            log = self._log(tmp)
            self.assertNotIn("aro hcp", log)
            self.assertNotIn("group create", log)

    def test_segredo_nao_aparece(self):
        with tempfile.TemporaryDirectory() as tmp:
            r = self._roda(tmp)
            self.assertIn("login --service-principal", self._log(tmp))
            self.assertNotIn(SEGREDO, r.stdout)
            self.assertNotIn(SEGREDO, r.stderr)

    def test_segredo_com_hifen_vai_em_um_argumento(self):
        with tempfile.TemporaryDirectory() as tmp:
            r = self._roda(tmp, AZURE_CLIENT_SECRET="-abc~123")
            self.assertIn(" --password=-abc~123", self._log(tmp))
            self.assertNotIn("-abc~123", r.stdout)
            self.assertNotIn("-abc~123", r.stderr)

    def test_verificar_com_service_principal(self):
        with tempfile.TemporaryDirectory() as tmp:
            self._roda(tmp, script="prereqs-azure.sh", args=("verificar",), STUB_USER_TYPE="servicePrincipal")
            log = self._log(tmp)
            self.assertIn("ad sp show --id client-id-stub", log)
            self.assertNotIn("signed-in-user", log)

    def test_verificar_com_usuario_humano(self):
        with tempfile.TemporaryDirectory() as tmp:
            self._roda(tmp, script="prereqs-azure.sh", args=("verificar",), STUB_USER_TYPE="user")
            log = self._log(tmp)
            self.assertIn("ad signed-in-user show", log)
            self.assertNotIn("ad sp show", log)


class TestJobCriarRender(unittest.TestCase):
    def test_job_render(self):
        docs = render(VALIDO)
        job = next(d for d in docs if d["kind"] == "Job" and d["metadata"]["name"] == "aro-hcp-teste-aro-criar")
        ann = job["metadata"]["annotations"]
        self.assertEqual(ann["argocd.argoproj.io/sync-wave"], "10")
        self.assertEqual(ann["argocd.argoproj.io/sync-options"], "Force=true,Replace=true")
        self.assertEqual(job["spec"]["backoffLimit"], 1)
        self.assertEqual(job["spec"]["activeDeadlineSeconds"], 7200)
        self.assertNotIn("ttlSecondsAfterFinished", job["spec"])
        pod = job["spec"]["template"]["spec"]
        c = pod["containers"][0]
        self.assertEqual(c["envFrom"][0]["secretRef"]["name"], "azure-sp")
        vols = {v["name"]: v for v in pod["volumes"]}
        self.assertEqual(vols["scripts"]["configMap"]["name"], "aro-hcp-teste-aro")
        mounts = {m["name"]: m["mountPath"] for m in c["volumeMounts"]}
        self.assertEqual(mounts["scripts"], "/scripts")
        env = {e["name"]: e.get("value") for e in c["env"]}
        self.assertEqual(env["ARO_HCP_ENV"], "/scripts/aro-hcp.env")
        self.assertEqual(env["ARO_HCP_LIB"], "/scripts/lib-az.sh")
        self.assertEqual(env["HOME"], "/tmp/az")
        self.assertEqual(env["AZURE_CONFIG_DIR"], "/tmp/az/.azure")
        self.assertEqual(env["PLATAFORMA_TENANT_ID"], "11111111-1111-1111-1111-111111111111")
        for e in c["env"]:
            v = e.get("value") or ""
            self.assertNotIn("clientSecret", v)
            self.assertNotIn("AZURE_CLIENT_SECRET=", v)
        self.assertEqual(pod["initContainers"][0]["image"], "quay.io/exemplo/cli")
        for cont in [pod["initContainers"][0], c]:
            sc = cont["securityContext"]
            self.assertIs(sc["allowPrivilegeEscalation"], False)
            self.assertEqual(sc["capabilities"]["drop"], ["ALL"])
            self.assertIs(sc["runAsNonRoot"], True)
            self.assertEqual(sc["seccompProfile"]["type"], "RuntimeDefault")
            self.assertNotIn("runAsUser", sc)

    def test_rbac_render(self):
        docs = render(VALIDO)
        tipos = {d["kind"] for d in docs}
        self.assertTrue({"ServiceAccount", "Role", "RoleBinding", "ClusterRole", "ClusterRoleBinding"} <= tipos)
        role = next(d for d in docs if d["kind"] == "Role")
        self.assertEqual(role["metadata"]["namespace"], "teste-aro")
        self.assertEqual(sorted(role["rules"][0]["verbs"]), ["create", "delete", "get", "patch", "update"])
        cr = next(d for d in docs if d["kind"] == "ClusterRole")
        self.assertEqual(cr["rules"][0]["resourceNames"], ["teste-aro"])


if __name__ == "__main__":
    unittest.main()
