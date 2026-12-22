"""Testes da etapa entra (entra-id.sh): app no Entra ID, segredo no cofre, external-auth, console, RBAC."""
import os
import subprocess
import tempfile
import unittest

from test_scripts import ENV_BASE, STUBS, copia_scripts, escreve_env

SEGREDO_APP = "app-s3gr3d0"
SEGREDO_B = "segredo-do-modelo-b"
SET_KV = "keyvault secret set --vault-name kv-plataforma --name entra-teste"
CONSOLE = "https://console-openshift-console.apps.teste.example.com"
NOME_SECRET = "entra-console-openshift-console"

ENV_ENTRA = {
    "PLATAFORMA_KEYVAULT": "kv-plataforma",
    "ENTRA_ADMINS": "ana@example.com bia@example.com",
    "ENTRA_CLIENT_ID": "",
}


class TestEntraId(unittest.TestCase):
    def _roda(self, tmp, env_arquivo=None, stdin="", **extra):
        copia = copia_scripts(tmp)
        env_file = os.path.join(tmp, "aro-hcp.env")
        escreve_env(env_file, {**ENV_BASE, **ENV_ENTRA, **(env_arquivo or {})})
        tmpdir = os.path.join(tmp, "t")
        os.makedirs(tmpdir)
        env = {
            "PATH": f"{STUBS}:{os.environ['PATH']}", "HOME": tmp, "TMPDIR": tmpdir,
            "ARO_HCP_ENV": env_file, "STUB_LOG": os.path.join(tmp, "az.log"), "STUB_DIR": tmp,
            "ENTRA_ESPERA_INTERVALO": "0", "ENTRA_ESPERA_SEGUNDOS": "3",
            "STUB_APP_SECRET": SEGREDO_APP,
            # padrão: tudo já existe (rerun)
            "STUB_APP_EXISTE": "1", "STUB_KV_SEGREDO": "existe", "STUB_EXTERNAL_AUTH": "existe",
        }
        env.update(extra)
        r = subprocess.run(["bash", os.path.join(copia, "entra-id.sh")], cwd=tmp, env=env,
                           input=stdin, capture_output=True, text=True)
        caminho = os.path.join(tmp, "az.log")
        log = ""
        if os.path.exists(caminho):
            with open(caminho) as f:
                log = f.read()
        self.assertEqual(os.listdir(tmpdir), [], "kubeconfig/segredo temporário não apagado")
        return r, log

    def _sem_segredo(self, r, log, *segredos):
        for s in (SEGREDO_APP, *segredos):
            self.assertNotIn(s, r.stdout)
            self.assertNotIn(s, r.stderr)
            self.assertNotIn(s, log)   # nem em argv do az/oc

    def _recebido_pelo_oc(self, tmp):
        with open(os.path.join(tmp, "oc-from-file")) as f:
            return f.read()

    @staticmethod
    def _valores(linha, flag):
        """Valores de uma opção do az na linha do log (até a próxima opção)."""
        tokens = linha.split()
        if flag not in tokens:
            return None
        vals = []
        for t in tokens[tokens.index(flag) + 1:]:
            if t.startswith("-"):
                break
            vals.append(t)
        return vals

    def _set_kv(self, log):
        return [l for l in log.splitlines() if SET_KV in l]

    def test_app_nova(self):
        with tempfile.TemporaryDirectory() as tmp:
            r, log = self._roda(tmp, STUB_APP_EXISTE="0", STUB_SP_FALTA="1",
                                STUB_KV_SEGREDO="falta", STUB_EXTERNAL_AUTH="falta")
            self.assertEqual(r.returncode, 0, r.stderr)
            self.assertEqual(log.count("ad app create"), 1)
            create = next(l for l in log.splitlines() if "ad app create" in l)
            # Web = só o console (confidencial); o oc é cliente público, sem segredo (AADSTS7000218)
            self.assertEqual(self._valores(create, "--web-redirect-uris"), [f"{CONSOLE}/auth/callback"])
            self.assertEqual(self._valores(create, "--public-client-redirect-uris"), ["http://localhost"])
            self.assertEqual(self._valores(create, "--is-fallback-public-client"), ["true"])
            self.assertIn("ad sp create --id app-id-stub", log)
            self.assertEqual(log.count("ad app credential reset"), 1)
            self.assertIn("--years 1", log)
            self.assertEqual(len(self._set_kv(log)), 1)
            self.assertIn("--tags appId=app-id-stub", self._set_kv(log)[0])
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

    def test_nome_do_app(self):
        with tempfile.TemporaryDirectory() as tmp:
            r, log = self._roda(tmp, STUB_APP_EXISTE="0")
            self.assertEqual(r.returncode, 0, r.stderr)
            self.assertIn("ad app list --display-name teste-auth", log)
            self.assertIn("ad app create --display-name teste-auth", log)

    def test_nome_parecido_nao_conta_como_o_app(self):
        # az ad app list --display-name casa por prefixo: teste-auth-old não é teste-auth
        with tempfile.TemporaryDirectory() as tmp:
            r, log = self._roda(tmp, STUB_APP_OUTROS="outro-id:teste-auth-old")
            self.assertEqual(r.returncode, 0, r.stderr)
            self.assertNotIn("ad app create", log)
            self.assertNotIn("outro-id", log)

    def test_so_nome_parecido_cria_o_app(self):
        with tempfile.TemporaryDirectory() as tmp:
            r, log = self._roda(tmp, STUB_APP_EXISTE="0", STUB_APP_OUTROS="outro-id:teste-auth-old")
            self.assertEqual(r.returncode, 0, r.stderr)
            self.assertEqual(log.count("ad app create"), 1)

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

    def test_app_existente_ganha_uri_que_falta(self):
        with tempfile.TemporaryDirectory() as tmp:
            r, log = self._roda(tmp, STUB_APP_URIS="https://antigo.example.com/auth/callback")
            self.assertEqual(r.returncode, 0, r.stderr)
            upd = next(l for l in log.splitlines() if "ad app update" in l)
            self.assertIn("--id app-id-stub", upd)
            self.assertEqual(sorted(self._valores(upd, "--web-redirect-uris")),
                             sorted(["https://antigo.example.com/auth/callback", f"{CONSOLE}/auth/callback"]))

    def test_app_antigo_com_localhost_na_web_vira_cliente_publico(self):
        # app criado pela versão antiga: localhost em Web e sem public client -> o oc login falha
        with tempfile.TemporaryDirectory() as tmp:
            r, log = self._roda(tmp, STUB_APP_URIS=f"http://localhost:8000 {CONSOLE}/auth/callback",
                                STUB_APP_PUB="", STUB_APP_FALLBACK="")
            self.assertEqual(r.returncode, 0, r.stderr)
            upds = [l for l in log.splitlines() if "ad app update" in l]
            self.assertEqual(len(upds), 1)
            self.assertEqual(self._valores(upds[0], "--web-redirect-uris"), [f"{CONSOLE}/auth/callback"])
            self.assertEqual(self._valores(upds[0], "--public-client-redirect-uris"), ["http://localhost"])
            self.assertEqual(self._valores(upds[0], "--is-fallback-public-client"), ["true"])

    def test_app_so_sem_public_client_liga_o_fluxo(self):
        with tempfile.TemporaryDirectory() as tmp:
            r, log = self._roda(tmp, STUB_APP_FALLBACK="false")
            self.assertEqual(r.returncode, 0, r.stderr)
            upd = next(l for l in log.splitlines() if "ad app update" in l)
            self.assertEqual(self._valores(upd, "--is-fallback-public-client"), ["true"])
            self.assertIsNone(self._valores(upd, "--web-redirect-uris"))

    def test_app_nova_com_segredo_antigo_regera(self):
        # cluster recriado: a app é nova, o segredo do cofre é da app antiga e não serve
        with tempfile.TemporaryDirectory() as tmp:
            r, log = self._roda(tmp, STUB_APP_EXISTE="0", STUB_KV_APPID="app-velha")
            self.assertEqual(r.returncode, 0, r.stderr)
            self.assertEqual(log.count("ad app credential reset"), 1)
            self.assertEqual(len(self._set_kv(log)), 1)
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
        with tempfile.TemporaryDirectory() as tmp:
            r, log = self._roda(tmp, STUB_APP_EXISTE="0", STUB_KV_APPID="app-velha", STUB_KV_SET_FALHA="1")
            self.assertNotEqual(r.returncode, 0)
            self.assertNotIn("oc create secret", log)
        with tempfile.TemporaryDirectory() as tmp:
            r, log = self._roda(tmp, STUB_KV_APPID="app-velha")
            self.assertEqual(r.returncode, 0, r.stderr)
            self.assertNotIn("ad app create", log)
            self.assertEqual(log.count("ad app credential reset"), 1)
            self.assertEqual(self._recebido_pelo_oc(tmp), SEGREDO_APP)

    def test_oc_sempre_no_kubeconfig_temporario_do_cluster(self):
        with tempfile.TemporaryDirectory() as tmp:
            r, log = self._roda(tmp)
            self.assertEqual(r.returncode, 0, r.stderr)
            rc = next(l for l in log.splitlines() if "request-credential" in l)
            self.assertIn("--context aro-teste", rc)
            with open(os.path.join(tmp, "oc-globais")) as f:
                globais = f.read().splitlines()
            self.assertTrue(globais)
            base = os.path.join(tmp, "t") + os.sep
            for g in globais:
                kc, ctx = g.split(" ")
                self.assertTrue(kc.startswith("--kubeconfig=" + base), g)
                self.assertEqual(ctx, "--context=aro-teste")

    def test_servidor_errado_nao_escreve(self):
        with tempfile.TemporaryDirectory() as tmp:
            r, log = self._roda(tmp, STUB_OC_SERVER="https://api.hub.example.com:6443")
            self.assertNotEqual(r.returncode, 0)
            self.assertIn("https://api.hub.example.com:6443", r.stderr)
            self.assertNotIn("oc apply", log)
            self.assertNotIn("oc create", log)

    def test_segredo_em_soft_delete_recuperado(self):
        with tempfile.TemporaryDirectory() as tmp:
            r, log = self._roda(tmp, STUB_KV_SEGREDO="deletado")
            self.assertEqual(r.returncode, 0, r.stderr)
            self.assertIn("keyvault secret recover --vault-name kv-plataforma --name entra-teste", log)
            self.assertNotIn("credential reset", log)

    def test_espera_nome_do_secret(self):
        with tempfile.TemporaryDirectory() as tmp:
            r, log = self._roda(tmp, STUB_OC_VAZIO_N="2")
            self.assertEqual(r.returncode, 0, r.stderr)
            self.assertEqual(log.count("oc get authentication.config cluster"), 3)

    def test_espera_nome_do_secret_estoura(self):
        with tempfile.TemporaryDirectory() as tmp:
            r, log = self._roda(tmp, STUB_OC_VAZIO_N="99", ENTRA_ESPERA_SEGUNDOS="0")
            self.assertNotEqual(r.returncode, 0)
            self.assertIn("authentication.config", r.stderr)
            self.assertNotIn("oc create secret", log)

    def test_apply_falha_nao_vaza_segredo(self):
        with tempfile.TemporaryDirectory() as tmp:
            r, log = self._roda(tmp, STUB_OC_APPLY_FALHA="1")
            self.assertNotEqual(r.returncode, 0)
            self.assertIn(f"não consegui aplicar o Secret openshift-config/{NOME_SECRET}", r.stderr)
            self._sem_segredo(r, log)
            self.assertNotIn("patch:", r.stdout + r.stderr)

    def test_admin_padrao_e_quem_esta_logado(self):
        with tempfile.TemporaryDirectory() as tmp:
            r, log = self._roda(tmp, env_arquivo={"ENTRA_ADMINS": ""})
            self.assertEqual(r.returncode, 0, r.stderr)
            self.assertIn("oc create clusterrolebinding aro-admin-0 --clusterrole=cluster-admin --user=eu@example.com", log)

    def test_admin_invalido_falha(self):
        with tempfile.TemporaryDirectory() as tmp:
            r, log = self._roda(tmp, env_arquivo={"ENTRA_ADMINS": "a@x.com;rm"})
            self.assertNotEqual(r.returncode, 0)
            self.assertIn("ENTRA_ADMINS", r.stderr)
            self.assertNotIn("ad app", log)

    def test_sem_keyvault_falha(self):
        with tempfile.TemporaryDirectory() as tmp:
            r, log = self._roda(tmp, env_arquivo={"PLATAFORMA_KEYVAULT": ""})
            self.assertNotEqual(r.returncode, 0)
            self.assertIn("PLATAFORMA_KEYVAULT", r.stderr)
            self.assertNotIn("ad app", log)

    def test_modelo_b_nao_mexe_no_app(self):
        with tempfile.TemporaryDirectory() as tmp:
            r, log = self._roda(tmp, env_arquivo={"ENTRA_CLIENT_ID": "cid-b"}, stdin=SEGREDO_B + "\n",
                                STUB_KV_SEGREDO="falta", STUB_EXTERNAL_AUTH="falta")
            self.assertEqual(r.returncode, 0, r.stderr)
            for proibido in ["ad app create", "ad app update", "credential reset", "ad sp create", "ad app list"]:
                self.assertNotIn(proibido, log)
            [linha] = self._set_kv(log)
            self.assertIn("--tags appId=cid-b", linha)
            with open(os.path.join(tmp, "kv-set-conteudo")) as f:
                self.assertEqual(f.read(), SEGREDO_B)   # o cofre recebeu o secret digitado
            self.assertIn("--issuer-audience [cid-b]", log)
            self._sem_segredo(r, log, SEGREDO_B)

    def test_modelo_b_avisa_o_que_falta_no_app_sem_alterar(self):
        with tempfile.TemporaryDirectory() as tmp:
            r, log = self._roda(tmp, env_arquivo={"ENTRA_CLIENT_ID": "cid-b"},
                                STUB_APP_URIS=f"http://localhost:8000 {CONSOLE}/auth/callback",
                                STUB_APP_PUB="", STUB_APP_FALLBACK="false", STUB_KV_APPID="cid-b")
            self.assertEqual(r.returncode, 0, r.stderr)
            self.assertNotIn("ad app update", log)
            saida = r.stdout + r.stderr
            self.assertIn("--public-client-redirect-uris http://localhost", saida)
            self.assertIn("--is-fallback-public-client true", saida)
            self.assertIn("equipe de nuvem", saida)

    def test_modelo_b_app_certo_sem_aviso(self):
        with tempfile.TemporaryDirectory() as tmp:
            r, log = self._roda(tmp, env_arquivo={"ENTRA_CLIENT_ID": "cid-b"}, STUB_KV_APPID="cid-b")
            self.assertEqual(r.returncode, 0, r.stderr)
            self.assertNotIn("--is-fallback-public-client", r.stdout + r.stderr)

    def test_modelo_b_segredo_ja_no_cofre_nao_pede_stdin(self):
        with tempfile.TemporaryDirectory() as tmp:
            r, log = self._roda(tmp, env_arquivo={"ENTRA_CLIENT_ID": "cid-b"}, stdin="",
                                STUB_KV_APPID="cid-b")
            self.assertEqual(r.returncode, 0, r.stderr)
            self.assertNotIn("secret set", log)

    def test_modelo_b_sem_secret_no_stdin_falha(self):
        with tempfile.TemporaryDirectory() as tmp:
            r, log = self._roda(tmp, env_arquivo={"ENTRA_CLIENT_ID": "cid-b"}, stdin="",
                                STUB_KV_SEGREDO="falta")
            self.assertNotEqual(r.returncode, 0)
            self.assertNotIn("secret set", log)


if __name__ == "__main__":
    unittest.main()
