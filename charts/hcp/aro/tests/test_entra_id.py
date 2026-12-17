"""Testes do Job entra-id: entra-id.sh (app, segredo no cofre, external-auth, console, RBAC) e render."""
import os
import shutil
import subprocess
import tempfile
import unittest

from helpers import render, render_falha
from test_importar import verifica_segredos_em_memoria
from test_scripts import ENV_BASE, FILES, STUBS, escreve_env

VALIDO = os.path.join(os.path.dirname(os.path.abspath(__file__)), "fixtures", "valido.yaml")
SEGREDO_SP = "s3gr3d0-teste"
SEGREDO_APP = "app-s3gr3d0"
SET_KV = "keyvault secret set --vault-name kv-plataforma --name entra-teste"
CONSOLE = "https://console-openshift-console.apps.teste.example.com"
NOME_SECRET = "entra-console-openshift-console"


class TestEntraIdScript(unittest.TestCase):
    def _roda(self, tmp, **extra):
        copia = os.path.join(tmp, "files")
        shutil.copytree(FILES, copia)
        env_file = os.path.join(tmp, "aro-hcp.env")
        escreve_env(env_file, ENV_BASE)
        tmpdir = os.path.join(tmp, "t")
        os.makedirs(tmpdir)
        os.makedirs(os.path.join(tmp, "segredos"))   # o emptyDir em memória do Job
        env = {
            "PATH": f"{STUBS}:{os.environ['PATH']}", "HOME": tmp, "TMPDIR": tmpdir,
            "ARO_HCP_ENV": env_file, "STUB_LOG": os.path.join(tmp, "az.log"), "STUB_DIR": tmp,
            "SEGREDOS_DIR": os.path.join(tmp, "segredos"),
            "AZURE_TENANT_ID": "t-hub", "PLATAFORMA_TENANT_ID": "t-hub",
            "AZURE_SUBSCRIPTION_ID": "sub-1", "AZURE_CLIENT_ID": "client-id-stub",
            "AZURE_CLIENT_SECRET": SEGREDO_SP,
            "PLATAFORMA_KEYVAULT": "kv-plataforma",
            "ENTRA_ADMINS": "ana@example.com bia@example.com",
            "ENTRA_SECRET_VALIDITY_YEARS": "1", "ENTRA_CALLBACK_PORT": "8000",
            "ENTRA_ESPERA_INTERVALO": "0", "ENTRA_ESPERA_SEGUNDOS": "3",
            "STUB_APP_SECRET": SEGREDO_APP,
            # padrão: tudo já existe (resync)
            "STUB_APP_EXISTE": "1", "STUB_KV_SEGREDO": "existe", "STUB_EXTERNAL_AUTH": "existe",
        }
        env.update(extra)
        r = subprocess.run(["bash", os.path.join(copia, "entra-id.sh")], cwd=tmp, env=env,
                           capture_output=True, text=True)
        caminho = os.path.join(tmp, "az.log")
        log = ""
        if os.path.exists(caminho):
            with open(caminho) as f:
                log = f.read()
        self.assertEqual(os.listdir(tmpdir), [], "nada pode ir para o TMPDIR do container")
        return r, log

    def _sem_segredo(self, r, log):
        for s in (SEGREDO_APP, SEGREDO_SP):
            self.assertNotIn(s, r.stdout)
            self.assertNotIn(s, r.stderr)
        self.assertNotIn(SEGREDO_APP, log)   # nem em argv do az/oc

    def _recebido_pelo_oc(self, tmp):
        with open(os.path.join(tmp, "oc-from-file")) as f:
            return f.read()

    def test_app_nova(self):
        with tempfile.TemporaryDirectory() as tmp:
            r, log = self._roda(tmp, STUB_APP_EXISTE="0", STUB_SP_FALTA="1",
                                STUB_KV_SEGREDO="falta", STUB_EXTERNAL_AUTH="falta")
            self.assertEqual(r.returncode, 0, r.stderr)
            self.assertEqual(log.count("ad app create"), 1)
            create = next(l for l in log.splitlines() if "ad app create" in l)
            self.assertIn("--display-name aro-hcp-teste", create)
            self.assertIn("http://localhost:8000", create)
            self.assertIn(f"{CONSOLE}/auth/callback", create)
            self.assertIn("ad sp create --id app-id-stub", log)
            self.assertEqual(log.count("ad app credential reset"), 1)
            self.assertIn("--years 1", log)
            self.assertEqual(log.count(SET_KV), 1)
            self.assertIn("--file", next(l for l in log.splitlines() if SET_KV in l))
            self.assertEqual(log.count("external-auth create"), 1)
            ea = next(l for l in log.splitlines() if "external-auth create" in l)
            for trecho in ["-g rg-teste", "--cluster-name teste", "-n entra",
                           "--issuer-url https://login.microsoftonline.com/t-hub/v2.0",
                           "--issuer-audience [app-id-stub]", "--username-claim preferred_username",
                           "--username-prefix-policy NoPrefix", "--claim groups",
                           "client-id=app-id-stub component-name=console auth-client-namespace=openshift-console type=Confidential",
                           "client-id=app-id-stub component-name=cli auth-client-namespace=openshift-console type=Public"]:
                self.assertIn(trecho, ea)
            self.assertIn(f"oc create secret generic {NOME_SECRET} -n openshift-config", log)
            self.assertEqual(self._recebido_pelo_oc(tmp), SEGREDO_APP)
            self.assertIn("oc create clusterrolebinding aro-admin-0 --clusterrole=cluster-admin --user=ana@example.com", log)
            self.assertIn("oc create clusterrolebinding aro-admin-1 --clusterrole=cluster-admin --user=bia@example.com", log)
            self._sem_segredo(r, log)
            self.assertEqual(os.listdir(os.path.join(tmp, "segredos")), [], "kubeconfig/segredo temporário não apagado")

    def test_app_existente_idempotente(self):
        with tempfile.TemporaryDirectory() as tmp:
            r, log = self._roda(tmp)
            self.assertEqual(r.returncode, 0, r.stderr)
            for proibido in ["ad app create", "ad app update", "ad sp create", "credential reset",
                             "secret set", "external-auth create", "secret recover"]:
                self.assertNotIn(proibido, log)
            self.assertIn(f"oc create secret generic {NOME_SECRET} -n openshift-config", log)
            self.assertIn("oc apply --server-side --force-conflicts -f -", log)
            self.assertEqual(self._recebido_pelo_oc(tmp), SEGREDO_APP)
            self._sem_segredo(r, log)
            self.assertEqual(os.listdir(os.path.join(tmp, "segredos")), [])

    def test_app_existente_ganha_uri_que_falta(self):
        with tempfile.TemporaryDirectory() as tmp:
            r, log = self._roda(tmp, STUB_APP_URIS="http://localhost:8000 https://antigo.example.com/auth/callback")
            self.assertEqual(r.returncode, 0, r.stderr)
            upd = next(l for l in log.splitlines() if "ad app update" in l)
            self.assertIn("--id app-id-stub", upd)
            for uri in ["http://localhost:8000", "https://antigo.example.com/auth/callback", f"{CONSOLE}/auth/callback"]:
                self.assertIn(uri, upd)

    def _set_kv(self, log):
        return [l for l in log.splitlines() if SET_KV in l]

    def test_app_nova_com_segredo_antigo_regera(self):
        # cluster recriado: a app é nova, o segredo do cofre é da app antiga e não serve
        with tempfile.TemporaryDirectory() as tmp:
            r, log = self._roda(tmp, STUB_APP_EXISTE="0", STUB_KV_APPID="app-velha")
            self.assertEqual(r.returncode, 0, r.stderr)
            self.assertEqual(log.count("ad app credential reset"), 1)
            self.assertEqual(len(self._set_kv(log)), 1)
            self._sem_segredo(r, log)

    def test_segredo_de_outra_app_regera_com_tag(self):
        with tempfile.TemporaryDirectory() as tmp:
            r, log = self._roda(tmp, STUB_KV_APPID="app-velha")
            self.assertEqual(r.returncode, 0, r.stderr)
            self.assertEqual(log.count("ad app credential reset"), 1)
            [linha] = self._set_kv(log)
            self.assertIn("--tags appId=app-id-stub", linha)
            self.assertEqual(self._recebido_pelo_oc(tmp), SEGREDO_APP)
            self._sem_segredo(r, log)

    def test_segredo_sem_tag_regera(self):
        with tempfile.TemporaryDirectory() as tmp:
            r, log = self._roda(tmp, STUB_KV_APPID="")
            self.assertEqual(r.returncode, 0, r.stderr)
            self.assertEqual(log.count("ad app credential reset"), 1)
            self.assertIn("--tags appId=app-id-stub", self._set_kv(log)[0])

    def test_segredo_com_tag_da_app_nao_regera(self):
        with tempfile.TemporaryDirectory() as tmp:
            r, log = self._roda(tmp, STUB_KV_APPID="app-id-stub")
            self.assertEqual(r.returncode, 0, r.stderr)
            self.assertNotIn("credential reset", log)
            self.assertNotIn("secret set", log)

    def test_rerun_depois_de_falha_no_secret_set_converge(self):
        # run 1: cluster recriado, app nova, segredo antigo no cofre; o secret set falha
        with tempfile.TemporaryDirectory() as tmp:
            r, log = self._roda(tmp, STUB_APP_EXISTE="0", STUB_KV_APPID="app-velha", STUB_KV_SET_FALHA="1")
            self.assertNotEqual(r.returncode, 0)
            self.assertNotIn("oc create secret", log)
        # run 2: a app já existe, o cofre continua com o segredo da app antiga
        with tempfile.TemporaryDirectory() as tmp:
            r, log = self._roda(tmp, STUB_KV_APPID="app-velha")
            self.assertEqual(r.returncode, 0, r.stderr)
            self.assertNotIn("ad app create", log)
            self.assertEqual(log.count("ad app credential reset"), 1)
            self.assertIn("--tags appId=app-id-stub", self._set_kv(log)[0])
            self.assertEqual(self._recebido_pelo_oc(tmp), SEGREDO_APP)

    def test_oc_sempre_no_kubeconfig_temporario_do_cluster(self):
        with tempfile.TemporaryDirectory() as tmp:
            r, log = self._roda(tmp)
            self.assertEqual(r.returncode, 0, r.stderr)
            self.assertIn("request-credential", log)
            rc = next(l for l in log.splitlines() if "request-credential" in l)
            self.assertIn("--context aro-teste", rc)
            with open(os.path.join(tmp, "oc-globais")) as f:
                globais = f.read().splitlines()
            self.assertTrue(globais)
            base = os.path.join(tmp, "segredos") + os.sep
            for g in globais:
                kc, ctx = g.split(" ")
                self.assertTrue(kc.startswith("--kubeconfig=" + base), g)
                self.assertTrue(kc.endswith("/kubeconfig"), g)
                self.assertEqual(ctx, "--context=aro-teste")
            self.assertIn("oc whoami --show-server", log)

    def test_servidor_errado_nao_escreve(self):
        # kubeconfig que cai no hub (in-cluster) em vez do cluster novo
        with tempfile.TemporaryDirectory() as tmp:
            r, log = self._roda(tmp, STUB_OC_SERVER="https://api.hub.example.com:6443")
            self.assertNotEqual(r.returncode, 0)
            self.assertIn("https://api.hub.example.com:6443", r.stderr)
            self.assertIn("https://api.teste.example.com:443", r.stderr)
            self.assertNotIn("oc apply", log)
            self.assertNotIn("oc create", log)
            self.assertEqual(os.listdir(os.path.join(tmp, "segredos")), [])

    def test_servidor_igual_com_barra_final(self):
        with tempfile.TemporaryDirectory() as tmp:
            r, log = self._roda(tmp, STUB_OC_SERVER="https://API.teste.example.com/")
            self.assertEqual(r.returncode, 0, r.stderr)
            self.assertIn("oc apply -f -", log)

    def test_segredo_em_soft_delete_recuperado(self):
        with tempfile.TemporaryDirectory() as tmp:
            r, log = self._roda(tmp, STUB_KV_SEGREDO="deletado")
            self.assertEqual(r.returncode, 0, r.stderr)
            self.assertIn("keyvault secret recover --vault-name kv-plataforma --name entra-teste", log)
            self.assertNotIn("credential reset", log)
            self.assertNotIn("secret set", log)
            self.assertEqual(self._recebido_pelo_oc(tmp), SEGREDO_APP)

    def test_soft_delete_sem_recuperar_falha(self):
        with tempfile.TemporaryDirectory() as tmp:
            r, log = self._roda(tmp, STUB_KV_SEGREDO="deletado", STUB_KV_RECOVER_FALHA="1")
            self.assertNotEqual(r.returncode, 0)
            self.assertIn("não consegui recuperar", r.stderr)
            self.assertIn("entra-teste", r.stderr)
            self.assertNotIn("external-auth create", log)
            self.assertNotIn("credential reset", log)

    def test_espera_nome_do_secret(self):
        with tempfile.TemporaryDirectory() as tmp:
            r, log = self._roda(tmp, STUB_OC_VAZIO_N="2")
            self.assertEqual(r.returncode, 0, r.stderr)
            self.assertEqual(log.count("oc get authentication.config cluster"), 3)
            self.assertIn(f"oc create secret generic {NOME_SECRET}", log)

    def test_espera_nome_do_secret_estoura(self):
        with tempfile.TemporaryDirectory() as tmp:
            r, log = self._roda(tmp, STUB_OC_VAZIO_N="99", ENTRA_ESPERA_SEGUNDOS="0")
            self.assertNotEqual(r.returncode, 0)
            self.assertIn("authentication.config", r.stderr)
            self.assertNotIn("oc create secret", log)
            self.assertEqual(os.listdir(os.path.join(tmp, "segredos")), [])

    def test_tenant_diferente_recusado(self):
        with tempfile.TemporaryDirectory() as tmp:
            r, log = self._roda(tmp, AZURE_TENANT_ID="t-outro")
            self.assertEqual(r.returncode, 2, r.stderr)
            self.assertIn("credencial de outro tenant", r.stderr)
            self.assertNotIn("ad app", log)
            self.assertNotIn("oc ", log)

    def test_apply_falha_nao_vaza_segredo(self):
        # o stub ecoa o corpo do patch (com o clientSecret) no stderr, como o kubectl
        with tempfile.TemporaryDirectory() as tmp:
            r, log = self._roda(tmp, STUB_OC_APPLY_FALHA="1")
            self.assertNotEqual(r.returncode, 0)
            self.assertIn(f"não consegui aplicar o Secret openshift-config/{NOME_SECRET}", r.stderr)
            self._sem_segredo(r, log)
            self.assertNotIn("patch:", r.stdout + r.stderr)
            self.assertEqual(os.listdir(os.path.join(tmp, "segredos")), [])

    def test_sem_admins(self):
        with tempfile.TemporaryDirectory() as tmp:
            r, log = self._roda(tmp, ENTRA_ADMINS="")
            self.assertEqual(r.returncode, 0, r.stderr)
            self.assertNotIn("clusterrolebinding", log)


class TestEntraIdRender(unittest.TestCase):
    def _job(self, *sets):
        docs = render(VALIDO, *sets)
        return [d for d in docs if d["kind"] == "Job" and d["metadata"]["name"] == "aro-hcp-teste-aro-entra-id"]

    def test_job_entra_desligado(self):
        self.assertEqual(self._job("entraId.enabled=false"), [])

    def test_job_render(self):
        [job] = self._job()
        ann = job["metadata"]["annotations"]
        self.assertEqual(ann["argocd.argoproj.io/sync-wave"], "20")
        self.assertEqual(ann["argocd.argoproj.io/sync-options"], "Force=true,Replace=true")
        self.assertEqual(job["spec"]["backoffLimit"], 1)
        self.assertEqual(job["spec"]["activeDeadlineSeconds"], 7200)
        pod = job["spec"]["template"]["spec"]
        self.assertEqual(pod["serviceAccountName"], "aro-hcp-teste-aro")
        c = pod["containers"][0]
        self.assertIn("/scripts/entra-id.sh", " ".join(c["command"]))
        self.assertEqual(c["envFrom"][0]["secretRef"]["name"], "azure-sp")
        env = {e["name"]: e.get("value") for e in c["env"]}
        self.assertEqual(env["ENTRA_ADMINS"], "admin@example.com")
        self.assertEqual(env["ENTRA_SECRET_VALIDITY_YEARS"], "1")
        self.assertEqual(env["ENTRA_CALLBACK_PORT"], "8000")
        self.assertEqual(env["PLATAFORMA_KEYVAULT"], "kv-plataforma")
        self.assertEqual(env["PLATAFORMA_TENANT_ID"], "11111111-1111-1111-1111-111111111111")
        self.assertEqual(env["ARO_HCP_ENV"], "/scripts/aro-hcp.env")
        self.assertEqual(env["HOME"], "/tmp/az")
        vols = {v["name"]: v for v in pod["volumes"]}
        self.assertEqual(vols["scripts"]["configMap"]["name"], "aro-hcp-teste-aro")
        for cont in [pod["initContainers"][0], c]:
            sc = cont["securityContext"]
            self.assertIs(sc["allowPrivilegeEscalation"], False)
            self.assertEqual(sc["capabilities"]["drop"], ["ALL"])
            self.assertIs(sc["runAsNonRoot"], True)
            self.assertEqual(sc["seccompProfile"]["type"], "RuntimeDefault")
            self.assertNotIn("runAsUser", sc)

    def test_job_segredos_em_memoria(self):
        [job] = self._job()
        verifica_segredos_em_memoria(self, job, "entra-id")

    def test_varios_admins(self):
        [job] = self._job("entraId.admins={a@x.com,b.c@y.org}", "entraId.secretValidity=2y")
        env = {e["name"]: e.get("value") for e in job["spec"]["template"]["spec"]["containers"][0]["env"]}
        self.assertEqual(env["ENTRA_ADMINS"], "a@x.com b.c@y.org")
        self.assertEqual(env["ENTRA_SECRET_VALIDITY_YEARS"], "2")

    def test_admin_invalido_falha(self):
        err = render_falha(VALIDO, "entraId.admins={a@x.com;rm}")
        self.assertIn("entraId.admins", err)

    def test_validade_invalida_falha(self):
        err = render_falha(VALIDO, "entraId.secretValidity=6m")
        self.assertIn("entraId.secretValidity", err)

    def test_porta_invalida_falha(self):
        err = render_falha(VALIDO, "entraId.callbackPort=70000")
        self.assertIn("entraId.callbackPort", err)


if __name__ == "__main__":
    unittest.main()
