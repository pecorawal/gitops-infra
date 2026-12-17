"""Testes da etapa importar (importar.sh): pull secret de creds/, ManagedCluster e auto-import no hub."""
import os
import subprocess
import tempfile
import unittest

import yaml

from test_scripts import ENV_BASE, STUBS, copia_scripts, escreve_env

PULL = '{"auths":{"registry.redhat.io":{"auth":"UFVMTC1TRUNSRVQtRkFMU08="}}}'
KUBECONFIG_FALSO = "KUBECONFIG-FALSO"
ENV_LAB = {**ENV_BASE, "HUB_CONTEXT": "teste", "ACM_HUB_CONTEXT": "hub"}


class TestImportar(unittest.TestCase):
    def _roda(self, tmp, env_arquivo=None, pull=PULL, **extra):
        copia = copia_scripts(tmp)
        env_file = os.path.join(tmp, "aro-hcp.env.teste")
        escreve_env(env_file, {**ENV_LAB, **(env_arquivo or {})})
        pull_file = os.path.join(tmp, "pull-secret.txt")
        if pull is not None:
            with open(pull_file, "w") as f:
                f.write(pull)
        tmpdir = os.path.join(tmp, "t")
        os.makedirs(tmpdir)
        env = {
            "PATH": f"{STUBS}:{os.environ['PATH']}", "HOME": tmp, "TMPDIR": tmpdir,
            "ARO_HCP_ENV": env_file, "PULL_SECRET_FILE": pull_file,
            "STUB_LOG": os.path.join(tmp, "az.log"), "STUB_DIR": tmp,
            "IMPORTAR_ESPERA_SEGUNDOS": "3", "IMPORTAR_ESPERA_INTERVALO": "0",
            # o kubeconfig da pessoa (com o hub) não pode ser usado para o cluster novo
            "KUBECONFIG": os.path.join(tmp, "kubeconfig-da-pessoa"),
        }
        env.update(extra)
        r = subprocess.run(["bash", os.path.join(copia, "importar.sh")], cwd=tmp, env=env,
                           capture_output=True, text=True)
        log = self._le(tmp, "az.log")
        self.assertEqual(os.listdir(tmpdir), [], "kubeconfig temporário não apagado")
        return r, log

    def _le(self, tmp, nome):
        caminho = os.path.join(tmp, nome)
        if not os.path.exists(caminho):
            return ""
        with open(caminho) as f:
            return f.read()

    def _aplicados_no_hub(self, tmp):
        docs = [d for d in yaml.safe_load_all(self._le(tmp, "oc-hub-apply")) if d]
        return {d["kind"]: d for d in docs}

    def _sem_vazamento(self, r, log):
        for s in (PULL, "UFVMTC1TRUNSRVQtRkFMU08=", KUBECONFIG_FALSO):
            self.assertNotIn(s, r.stdout)
            self.assertNotIn(s, r.stderr)
            self.assertNotIn(s, log)

    def test_importa(self):
        with tempfile.TemporaryDirectory() as tmp:
            r, log = self._roda(tmp)
            self.assertEqual(r.returncode, 0, r.stderr)
            linhas = log.splitlines()
            i_cred = next(i for i, l in enumerate(linhas) if "request-credential" in l)
            i_pull = next(i for i, l in enumerate(linhas)
                          if "create secret generic additional-pull-secret -n kube-system" in l)
            i_mc = next(i for i, l in enumerate(linhas) if l == "oc apply -f -")   # ManagedCluster
            self.assertLess(i_cred, i_pull)
            self.assertLess(i_pull, i_mc)
            pull_linha = linhas[i_pull]
            self.assertIn("--type=kubernetes.io/dockerconfigjson", pull_linha)
            self.assertEqual(self._le(tmp, "oc-from-file-.dockerconfigjson"), PULL)
            # o pull secret vai para o cluster novo, no kubeconfig temporário
            globais = [g for g in self._le(tmp, "oc-globais").splitlines() if "--kubeconfig=" + tmp in g]
            self.assertTrue(globais)
            for g in globais:
                self.assertIn("--context=aro-teste", g)
            self.assertEqual(set(self._le(tmp, "oc-hub").split()), {"context=hub"})
            aplicados = self._aplicados_no_hub(tmp)
            self.assertIn("ManagedCluster", aplicados)
            self.assertIn("KlusterletAddonConfig", aplicados)
            self.assertIn("auto-import-secret", self._le(tmp, "oc-hub-apply"))
            self.assertEqual(self._le(tmp, "oc-from-file-kubeconfig").strip().splitlines()[-1], KUBECONFIG_FALSO)
            self.assertIn("--from-literal=autoImportRetry=5", log)
            self.assertIn("oc apply --server-side --force-conflicts -f -", log)
            self._sem_vazamento(r, log)

    def test_rotulos(self):
        with tempfile.TemporaryDirectory() as tmp:
            r, log = self._roda(tmp, env_arquivo={"ACM_LABELS": "env=dev cloud=GCP", "ACM_CLUSTERSET": "lab"})
            self.assertEqual(r.returncode, 0, r.stderr)
            mc = self._aplicados_no_hub(tmp)["ManagedCluster"]
            self.assertEqual(mc["metadata"]["name"], "teste")
            self.assertTrue(mc["spec"]["hubAcceptsClient"])
            self.assertEqual(mc["metadata"]["labels"], {
                "env": "dev", "cloud": "Azure", "vendor": "OpenShift",
                "cluster.open-cluster-management.io/clusterset": "lab",
                "apps.open-cluster-management.io/replicate-to-argocd": "true",
            })
            kac = self._aplicados_no_hub(tmp)["KlusterletAddonConfig"]
            self.assertEqual(kac["metadata"]["namespace"], "teste")
            for addon in ("applicationManager", "policyController", "searchCollector", "certPolicyController"):
                self.assertTrue(kac["spec"][addon]["enabled"], addon)

    def test_rotulos_padrao(self):
        with tempfile.TemporaryDirectory() as tmp:
            r, log = self._roda(tmp)
            mc = self._aplicados_no_hub(tmp)["ManagedCluster"]
            self.assertEqual(mc["metadata"]["labels"]["env"], "lab")
            self.assertEqual(mc["metadata"]["labels"]["cluster.open-cluster-management.io/clusterset"], "non-pro")

    def test_rotulo_invalido_falha(self):
        with tempfile.TemporaryDirectory() as tmp:
            r, log = self._roda(tmp, env_arquivo={"ACM_LABELS": "env=dev semvalor"})
            self.assertNotEqual(r.returncode, 0)
            self.assertIn("ACM_LABELS", r.stderr)
            self.assertNotIn("az ", log)

    def test_ja_importado(self):
        with tempfile.TemporaryDirectory() as tmp:
            r, log = self._roda(tmp, STUB_OC_MC_AVAILABLE="1")
            self.assertEqual(r.returncode, 0, r.stderr)
            self.assertIn("já importado", r.stdout)
            self.assertNotIn("request-credential", log)

    def test_sem_pull_secret(self):
        with tempfile.TemporaryDirectory() as tmp:
            r, log = self._roda(tmp, pull=None)
            self.assertNotEqual(r.returncode, 0)
            self.assertIn("console.redhat.com", r.stderr)
            self.assertEqual(log, "")

    def test_pull_secret_invalido(self):
        for conteudo in ("", "nao-e-json", '{"auths":{}}'):
            with tempfile.TemporaryDirectory() as tmp:
                r, log = self._roda(tmp, pull=conteudo)
                self.assertNotEqual(r.returncode, 0, conteudo)
                self.assertIn("console.redhat.com", r.stderr)
                self.assertEqual(log, "")

    def test_contexto_do_hub_no_env_do_laboratorio(self):
        with tempfile.TemporaryDirectory() as tmp:
            r, log = self._roda(tmp, env_arquivo={"HUB_CONTEXT": "hub"})
            self.assertNotEqual(r.returncode, 0)
            self.assertIn("HUB_CONTEXT", r.stderr)
            self.assertEqual(log, "")

    def test_hub_expirado(self):
        with tempfile.TemporaryDirectory() as tmp:
            r, log = self._roda(tmp, STUB_OC_WHOAMI_FALHA="1")
            self.assertNotEqual(r.returncode, 0)
            self.assertIn("renove", r.stderr)
            self.assertNotIn("request-credential", log)

    def test_espera_estoura(self):
        with tempfile.TemporaryDirectory() as tmp:
            r, log = self._roda(tmp, STUB_OC_MC_NUNCA="1", IMPORTAR_ESPERA_SEGUNDOS="0")
            self.assertNotEqual(r.returncode, 0)
            self.assertIn("open-cluster-management-agent", r.stderr)

    def test_apply_falha_nao_vaza(self):
        with tempfile.TemporaryDirectory() as tmp:
            r, log = self._roda(tmp, STUB_OC_APPLY_FALHA="1")
            self.assertNotEqual(r.returncode, 0)
            self._sem_vazamento(r, log)
            self.assertNotIn("patch:", r.stdout + r.stderr)


class TestAcessoGuarda(unittest.TestCase):
    def test_acesso_recusa_contexto_hub_em_env_de_laboratorio(self):
        with tempfile.TemporaryDirectory() as tmp:
            copia = copia_scripts(tmp)
            env_file = os.path.join(tmp, "aro-hcp.env.lab")
            escreve_env(env_file, {**ENV_BASE, "HUB_CONTEXT": "hub"})
            env = {"PATH": f"{STUBS}:{os.environ['PATH']}", "HOME": tmp, "ARO_HCP_ENV": env_file,
                   "STUB_LOG": os.path.join(tmp, "az.log")}
            r = subprocess.run(["bash", os.path.join(copia, "criar-cluster.sh"), "acesso"],
                               cwd=tmp, env=env, capture_output=True, text=True)
            self.assertNotEqual(r.returncode, 0)
            self.assertIn("HUB_CONTEXT", r.stderr)
            log = os.path.join(tmp, "az.log")
            self.assertFalse(os.path.exists(log) and "request-credential" in open(log).read())

    def test_acesso_recusa_contexto_do_hub_com_outro_nome(self):
        with tempfile.TemporaryDirectory() as tmp:
            copia = copia_scripts(tmp)
            env_file = os.path.join(tmp, "aro-hcp.env.lab")
            escreve_env(env_file, {**ENV_BASE, "HUB_CONTEXT": "raiz", "ACM_HUB_CONTEXT": "raiz"})
            env = {"PATH": f"{STUBS}:{os.environ['PATH']}", "HOME": tmp, "ARO_HCP_ENV": env_file,
                   "STUB_LOG": os.path.join(tmp, "az.log")}
            r = subprocess.run(["bash", os.path.join(copia, "criar-cluster.sh"), "acesso"],
                               cwd=tmp, env=env, capture_output=True, text=True)
            self.assertNotEqual(r.returncode, 0)
            self.assertIn("HUB_CONTEXT", r.stderr)
            self.assertFalse(os.path.exists(os.path.join(tmp, "az.log")))

    def test_criar_cluster_importar_sem_pull_secret_para_antes_do_az(self):
        with tempfile.TemporaryDirectory() as tmp:
            copia = copia_scripts(tmp)
            env_file = os.path.join(tmp, "aro-hcp.env.lab")
            escreve_env(env_file, ENV_LAB)
            env = {"PATH": f"{STUBS}:{os.environ['PATH']}", "HOME": tmp, "ARO_HCP_ENV": env_file,
                   "PULL_SECRET_FILE": os.path.join(tmp, "nao-existe.txt"),
                   "STUB_LOG": os.path.join(tmp, "az.log")}
            r = subprocess.run(["bash", os.path.join(copia, "criar-cluster.sh"), "importar"],
                               cwd=tmp, env=env, capture_output=True, text=True)
            self.assertNotEqual(r.returncode, 0)
            self.assertIn("console.redhat.com", r.stderr)
            self.assertFalse(os.path.exists(os.path.join(tmp, "az.log")), "nenhum az antes do aviso")

    def test_criar_cluster_tem_etapa_importar(self):
        with tempfile.TemporaryDirectory() as tmp:
            copia = copia_scripts(tmp)
            env_file = os.path.join(tmp, "aro-hcp.env")
            escreve_env(env_file, ENV_BASE)
            env = {"PATH": f"{STUBS}:{os.environ['PATH']}", "HOME": tmp, "ARO_HCP_ENV": env_file,
                   "STUB_ACCOUNT_FAIL": "1"}
            r = subprocess.run(["bash", os.path.join(copia, "criar-cluster.sh"), "importar", "--dry-run"],
                               cwd=tmp, env=env, capture_output=True, text=True)
            self.assertNotIn("etapa desconhecida", r.stderr)


if __name__ == "__main__":
    unittest.main()
