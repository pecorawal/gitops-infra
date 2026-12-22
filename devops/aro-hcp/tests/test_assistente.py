"""Testes do assistente do cluster raiz (assistente.sh, chamado pelo ./raiz.sh no container).

Os scripts de cada etapa (prereqs-azure.sh, criar-cluster.sh, keyvault-plataforma.sh,
quay-storage-azure.sh) são trocados por versões falsas que só registram a chamada: aqui se
testa a ordem, as guardas, o --dry-run, a retomada e que nenhum segredo aparece.
"""
import os
import stat
import subprocess
import tempfile
import textwrap
import unittest

from test_scripts import ENV_BASE, SCRIPTS_DIR, copia_scripts, escreve_env

SENTINELA_ESO = "eso-s3gr3d0-sentinela"
TOKEN_QUAY = "quay-t0ken-sentinela"
ENV_HUB = {**ENV_BASE, "HUB_CONTEXT": "hub", "PLATAFORMA_KEYVAULT": "kv-plat",
           "PLATAFORMA_RG": "rg-plat", "ESO_SP_APPID": "", "ENTRA_CLIENT_ID": ""}

STUB_AZ = r'''#!/usr/bin/env bash
printf 'az %s\n' "$*" >> "$LOG"
S=$STATE
case "$*" in
  "account show"*tenantId*) echo t-hub ;;
  "account show"*) [[ -e $S/sem-login ]] && exit 1; echo '{"id":"sub-1","name":"assinatura"}' ;;
  "login"*) rm -f "$S/sem-login" ;;
  "ad app list"*) [[ -e $S/eso-app ]] && printf 'eso-id\tteste-eso\n'; true ;;
  "ad app create"*) touch "$S/eso-app"; echo eso-id ;;
  "ad sp show"*) [[ -e $S/eso-app || "$*" != *eso-id* ]] ;;
  "ad sp create"*) true ;;
  "ad app credential reset"*) echo "$SENTINELA" ;;
  "ad signed-in-user show"*) echo me-oid ;;
  "keyvault show"*) echo /kv/id ;;
  "role assignment list"*) [[ -e $S/papel ]] && echo 1 || echo 0 ;;
  "role assignment create"*) touch "$S/papel" ;;
  "aro hcp cluster show"*api.url*) echo https://api.teste.example.com:443 ;;
  "aro hcp cluster show"*console.url*) echo https://console-openshift-console.apps.teste.example.com ;;
esac
exit 0
'''

STUB_OC = r'''#!/usr/bin/env bash
printf 'oc %s\n' "$*" >> "$LOG"
S=$STATE
args=" $* "
case "$args" in
  *" whoami "*) [[ -e $S/sem-acesso ]] && exit 1; echo admin ;;
  *" get secret "*)
    n=$(sed -E 's/.* get secret ([^ ]+).*/\1/' <<<"$*"); [[ -e $S/secret-$n ]] ;;
  *" create secret "*)
    n=$(sed -E 's/.* create secret [a-z-]+ ([^ ]+).*/\1/' <<<"$*")
    [[ "$args" == *"/dev/stdin"* ]] && cat > "$S/recebido-$n"
    touch "$S/secret-$n" ;;
  *" get namespace "*|*" get ns "*) true ;;
  *" get route "*) echo quay.apps.teste.example.com ;;
  *" get applications.argoproj.io "*)
    echo '{"items":[{"metadata":{"name":"hub-acm"},"status":{"sync":{"status":"Synced"},"health":{"status":"Healthy"}}}]}' ;;
  *) true ;;
esac
'''

STUB_CURL = r'''#!/usr/bin/env bash
printf 'curl %s\n' "$*" >> "$LOG"
case "$*" in
  *health/instance*) echo 200 ;;
  *user/initialize*) cat >/dev/null; [[ -e $STATE/quay-com-usuario ]] && echo '{"message":"Cannot initialize user in a non-empty database"}' || echo "{\"access_token\":\"$TOKEN_QUAY\"}" ;;
esac
'''

FALSO = r'''#!/usr/bin/env bash
printf '%s %s\n' "$(basename "$0")" "$*" >> "$LOG"
[[ " ${FALHA:-} " == *" $(basename "$0") "* ]] && { echo "falhou de propósito" >&2; exit 1; }
exit 0
'''


class TestAssistente(unittest.TestCase):
    def _monta(self, tmp, env=None, quay=True, pull_secret=True):
        files = copia_scripts(tmp)
        with open(os.path.join(SCRIPTS_DIR, "aro-hcp.env.example")) as f:
            exemplo = f.read()
        with open(os.path.join(files, "aro-hcp.env.example"), "w") as f:
            f.write(exemplo)
        for nome in ["prereqs-azure.sh", "criar-cluster.sh"]:
            self._exe(os.path.join(files, nome), FALSO)
        for nome in ["keyvault-plataforma.sh", "quay-storage-azure.sh"]:
            self._exe(os.path.join(tmp, "bootstrap/0-hub/scripts", nome), FALSO)
        for nome in ["00-gitops-operator.yaml", "01-argocd-rbac.yaml", "02-raiz-plataforma.yaml"]:
            self._arq(os.path.join(tmp, "bootstrap/0-hub", nome), "kind: X\n")
        self._arq(os.path.join(tmp, "plataforma/catalogo/values.yaml"), textwrap.dedent(f"""\
            operadores:
              acm:
                enabled: true
              quay:
                enabled: {'true' if quay else 'false'}
                canal: stable-5.0
            """))
        if pull_secret:
            self._arq(os.path.join(tmp, "creds/pull-secret.txt"), '{"auths":{"registry.redhat.io":{}}}')
        bindir = os.path.join(tmp, "bin")
        self._exe(os.path.join(bindir, "az"), STUB_AZ)
        self._exe(os.path.join(bindir, "oc"), STUB_OC)
        self._exe(os.path.join(bindir, "curl"), STUB_CURL)
        os.makedirs(os.path.join(tmp, "estado"), exist_ok=True)
        self.env_file = os.path.join(tmp, "aro-hcp.env")
        if env is not False:
            escreve_env(self.env_file, {**ENV_HUB, **(env or {})})
        return files

    @staticmethod
    def _arq(caminho, conteudo):
        os.makedirs(os.path.dirname(caminho), exist_ok=True)
        with open(caminho, "w") as f:
            f.write(conteudo)

    def _exe(self, caminho, conteudo):
        self._arq(caminho, conteudo)
        os.chmod(caminho, 0o755)

    def _estado(self, tmp, *nomes):
        for n in nomes:
            open(os.path.join(tmp, "estado", n), "w").close()

    def _roda(self, tmp, files, *args, stdin="", **extra):
        env = {
            "PATH": f"{os.path.join(tmp, 'bin')}:{os.environ['PATH']}", "HOME": tmp,
            "ARO_HCP_ENV": self.env_file, "LOG": os.path.join(tmp, "log"),
            "STATE": os.path.join(tmp, "estado"), "SENTINELA": SENTINELA_ESO, "TOKEN_QUAY": TOKEN_QUAY,
            "ESPERA_INTERVALO": "0", "ESPERA_SEGUNDOS": "2", "TMPDIR": tmp,
        }
        env.update(extra)
        r = subprocess.run(["bash", os.path.join(files, "assistente.sh"), *args], cwd=tmp, env=env,
                           input=stdin, capture_output=True, text=True)
        log = ""
        if os.path.exists(env["LOG"]):
            with open(env["LOG"]) as f:
                log = f.read()
        return r, log

    def _sem_segredo(self, r, log, tmp):
        for s in (SENTINELA_ESO, TOKEN_QUAY):
            self.assertNotIn(s, r.stdout)
            self.assertNotIn(s, r.stderr)
            self.assertNotIn(s, log)

    @staticmethod
    def _indice(log, trecho):
        linhas = log.splitlines()
        return next(i for i, l in enumerate(linhas) if trecho in l)

    # ---- fluxo completo --------------------------------------------------------
    def test_tudo_na_ordem(self):
        with tempfile.TemporaryDirectory() as tmp:
            files = self._monta(tmp)
            r, log = self._roda(tmp, files)
            self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
            ordem = ["prereqs-azure.sh tudo", "criar-cluster.sh tudo", "keyvault-plataforma.sh",
                     "criar-cluster.sh entra", "additional-pull-secret",
                     "apply -f bootstrap/0-hub/00-gitops-operator.yaml",
                     "apply -f bootstrap/0-hub/01-argocd-rbac.yaml", "quay-storage-azure.sh",
                     "apply -f bootstrap/0-hub/02-raiz-plataforma.yaml", "azure-kv-eso",
                     "user/initialize", "get applications.argoproj.io"]
            idx = [self._indice(log, t) for t in ordem]
            self.assertEqual(idx, sorted(idx), log)
            self._sem_segredo(r, log, tmp)

    def test_oc_sempre_no_contexto_do_hub(self):
        with tempfile.TemporaryDirectory() as tmp:
            files = self._monta(tmp)
            r, log = self._roda(tmp, files)
            self.assertEqual(r.returncode, 0, r.stderr)
            for l in log.splitlines():
                if l.startswith("oc "):
                    self.assertIn("--context hub", l)

    def test_keyvault_recebe_o_sp_do_eso_e_quem_roda_ganha_officer(self):
        with tempfile.TemporaryDirectory() as tmp:
            files = self._monta(tmp)
            r, log = self._roda(tmp, files, "cofre")
            self.assertEqual(r.returncode, 0, r.stderr)
            self.assertIn("ad app create --display-name teste-eso", log)
            kv = log.splitlines()[self._indice(log, "keyvault-plataforma.sh")]
            for t in ["-n kv-plat", "-g rg-plat", "-l canadacentral", "--eso-sp eso-id"]:
                self.assertIn(t, kv)
            criar = log.splitlines()[self._indice(log, "role assignment create")]
            self.assertIn("--assignee-object-id me-oid", criar)
            self.assertIn("--assignee-principal-type User", criar)
            self.assertIn("Key Vault Secrets Officer", criar)

    def test_cofre_idempotente(self):
        with tempfile.TemporaryDirectory() as tmp:
            files = self._monta(tmp)
            self._estado(tmp, "eso-app", "papel")
            r, log = self._roda(tmp, files, "cofre")
            self.assertEqual(r.returncode, 0, r.stderr)
            self.assertNotIn("ad app create", log)
            self.assertNotIn("role assignment create", log)

    def test_eso_sp_do_modelo_b_nao_cria_app(self):
        with tempfile.TemporaryDirectory() as tmp:
            files = self._monta(tmp, env={"ESO_SP_APPID": "eso-b"})
            r, log = self._roda(tmp, files, "cofre")
            self.assertEqual(r.returncode, 0, r.stderr)
            self.assertNotIn("ad app create", log)
            self.assertIn("--eso-sp eso-b", log)

    # ---- guardas e retomada -------------------------------------------------------
    def test_falha_para_e_retoma(self):
        with tempfile.TemporaryDirectory() as tmp:
            files = self._monta(tmp)
            r, log = self._roda(tmp, files, FALHA="criar-cluster.sh")
            self.assertNotEqual(r.returncode, 0)
            self.assertIn("criar-cluster.sh tudo", log)
            self.assertNotIn("keyvault-plataforma.sh", log)
            self.assertIn("./raiz.sh", r.stdout + r.stderr)   # diz como continuar
            r2, log2 = self._roda(tmp, files)
            self.assertEqual(r2.returncode, 0, r2.stderr)
            self.assertIn("get applications.argoproj.io", log2)

    def test_so_as_etapas_pedidas(self):
        with tempfile.TemporaryDirectory() as tmp:
            files = self._monta(tmp)
            r, log = self._roda(tmp, files, "azure")
            self.assertEqual(r.returncode, 0, r.stderr)
            self.assertIn("prereqs-azure.sh tudo", log)
            self.assertNotIn("criar-cluster.sh", log)
            self.assertNotIn("oc ", log)

    def test_etapa_desconhecida(self):
        with tempfile.TemporaryDirectory() as tmp:
            files = self._monta(tmp)
            r, log = self._roda(tmp, files, "nada")
            self.assertNotEqual(r.returncode, 0)
            self.assertIn("etapa desconhecida: nada", r.stderr)
            self.assertEqual(log, "")

    def test_dry_run_so_le(self):
        with tempfile.TemporaryDirectory() as tmp:
            files = self._monta(tmp)
            r, log = self._roda(tmp, files, "--dry-run")
            self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
            self.assertIn("prereqs-azure.sh tudo --dry-run", log)
            self.assertIn("criar-cluster.sh tudo --dry-run", log)
            for proibido in ["oc --context hub apply", "oc --context hub create", "ad app create",
                             "credential reset", "role assignment create", "user/initialize",
                             "quay-storage-azure.sh"]:
                self.assertNotIn(proibido, log)

    def test_sem_pull_secret_para_antes_do_azure(self):
        with tempfile.TemporaryDirectory() as tmp:
            files = self._monta(tmp, pull_secret=False)
            r, log = self._roda(tmp, files)
            self.assertNotEqual(r.returncode, 0)
            self.assertIn("console.redhat.com", r.stderr)
            self.assertNotIn("prereqs-azure.sh", log)

    def test_sem_login_usa_device_code(self):
        with tempfile.TemporaryDirectory() as tmp:
            files = self._monta(tmp)
            self._estado(tmp, "sem-login")
            r, log = self._roda(tmp, files, "login")
            self.assertEqual(r.returncode, 0, r.stderr)
            self.assertIn("az login --use-device-code", log)

    def test_hub_sem_acesso_renova(self):
        with tempfile.TemporaryDirectory() as tmp:
            files = self._monta(tmp)
            self._estado(tmp, "sem-acesso")
            r, log = self._roda(tmp, files, "hub")
            self.assertIn("criar-cluster.sh acesso", log)

    # ---- parâmetros -------------------------------------------------------------
    def test_parametros_gera_env_com_as_sugestoes(self):
        with tempfile.TemporaryDirectory() as tmp:
            files = self._monta(tmp, env=False)
            r, log = self._roda(tmp, files, "parametros", stdin="\n" * 80)
            self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
            with open(self.env_file) as f:
                conteudo = f.read()
            self.assertNotRegex(conteudo, r'(?m)^[A-Z0-9_]+="?PLACEHOLDER')   # a regra dos scripts
            self.assertIn('LOCATION="canadacentral"', conteudo)
            self.assertRegex(conteudo, r'(?m)^PLATAFORMA_KEYVAULT="kv-plat-[0-9a-f]{6}"')
            self.assertIn('PLATAFORMA_RG="${CUSTOMER_RG_NAME}"', conteudo)
            self.assertIn('HUB_CONTEXT="hub"', conteudo)
            self.assertEqual(stat.S_IMODE(os.stat(self.env_file).st_mode), 0o600)

    def test_parametros_aceita_resposta(self):
        with tempfile.TemporaryDirectory() as tmp:
            files = self._monta(tmp, env=False)
            r, _ = self._roda(tmp, files, "parametros", stdin="\neastus2\nmeu-hub\n" + "\n" * 80)
            self.assertEqual(r.returncode, 0, r.stderr)
            with open(self.env_file) as f:
                conteudo = f.read()
            self.assertIn('LOCATION="eastus2"', conteudo)
            self.assertIn('CLUSTER_NAME="meu-hub"', conteudo)

    def test_env_com_placeholder_para(self):
        with tempfile.TemporaryDirectory() as tmp:
            files = self._monta(tmp, env={"LOCATION": "PLACEHOLDER"})
            r, log = self._roda(tmp, files)
            self.assertNotEqual(r.returncode, 0)
            self.assertIn("LOCATION", r.stderr)
            self.assertEqual(log, "")

    # ---- segredos ---------------------------------------------------------------
    def test_segredo_do_eso_vai_direto_para_o_cluster(self):
        with tempfile.TemporaryDirectory() as tmp:
            files = self._monta(tmp)
            self._estado(tmp, "eso-app")
            r, log = self._roda(tmp, files, "hub")
            self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
            with open(os.path.join(tmp, "estado", "recebido-azure-kv-eso")) as f:
                self.assertEqual(f.read(), SENTINELA_ESO)       # sem \n no final
            self.assertIn("--from-literal=clientId=eso-id", log)
            self.assertIn("ad app credential reset --id eso-id --append", log)
            self._sem_segredo(r, log, tmp)

    def test_segredo_do_eso_existente_nao_regera(self):
        with tempfile.TemporaryDirectory() as tmp:
            files = self._monta(tmp)
            self._estado(tmp, "eso-app", "secret-azure-kv-eso", "secret-additional-pull-secret")
            r, log = self._roda(tmp, files, "hub")
            self.assertEqual(r.returncode, 0, r.stderr)
            self.assertNotIn("credential reset", log)
            self.assertNotIn("create secret", log)

    def test_modelo_b_le_o_segredo_do_eso_sem_eco(self):
        with tempfile.TemporaryDirectory() as tmp:
            files = self._monta(tmp, env={"ESO_SP_APPID": "eso-b"})
            r, log = self._roda(tmp, files, "hub", stdin=SENTINELA_ESO + "\n")
            self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
            self.assertNotIn("credential reset", log)
            with open(os.path.join(tmp, "estado", "recebido-azure-kv-eso")) as f:
                self.assertEqual(f.read(), SENTINELA_ESO)
            self.assertIn("--from-literal=clientId=eso-b", log)
            self._sem_segredo(r, log, tmp)

    def test_quay_desligado_nao_roda_storage_nem_quay(self):
        with tempfile.TemporaryDirectory() as tmp:
            files = self._monta(tmp, quay=False)
            r, log = self._roda(tmp, files)
            self.assertEqual(r.returncode, 0, r.stderr)
            self.assertNotIn("quay-storage-azure.sh", log)
            self.assertNotIn("user/initialize", log)

    def test_quay_inicializa_e_grava_creds_600(self):
        with tempfile.TemporaryDirectory() as tmp:
            files = self._monta(tmp)
            r, log = self._roda(tmp, files, "quay")
            self.assertEqual(r.returncode, 0, r.stdout + r.stderr)
            creds = os.path.join(tmp, "creds", "quay-admin.txt")
            self.assertEqual(stat.S_IMODE(os.stat(creds).st_mode), 0o600)
            with open(creds) as f:
                c = f.read()
            self.assertIn("QUAY_URL=https://quay.apps.teste.example.com", c)
            self.assertIn(f"QUAY_API_TOKEN={TOKEN_QUAY}", c)
            senha = next(l.split("=", 1)[1] for l in c.splitlines() if l.startswith("QUAY_PASSWORD="))
            self.assertTrue(len(senha) >= 16)
            self.assertNotIn(senha, r.stdout + r.stderr)
            self.assertNotIn(senha, log)   # nem em argv do curl
            self._sem_segredo(r, log, tmp)

    def test_quay_ja_inicializado_nao_regrava(self):
        with tempfile.TemporaryDirectory() as tmp:
            files = self._monta(tmp)
            self._arq(os.path.join(tmp, "creds", "quay-admin.txt"),
                      "QUAY_URL=https://quay.apps.teste.example.com\nQUAY_USER=quayadmin\n")
            r, log = self._roda(tmp, files, "quay")
            self.assertEqual(r.returncode, 0, r.stderr)
            self.assertNotIn("user/initialize", log)

    def _eso_values(self, tmp, cofre):
        self._arq(os.path.join(tmp, "plataforma/operadores/eso/values.yaml"), textwrap.dedent(f"""\
            clusterSecretStore:
              azureKv:
                enabled: true
                vaultUrl: "https://{cofre}.vault.azure.net"   # comentário
            """))

    def test_hub_avisa_cofre_do_catalogo_diferente(self):
        with tempfile.TemporaryDirectory() as tmp:
            files = self._monta(tmp)
            self._eso_values(tmp, "kv-de-outro-hub")
            self._estado(tmp, "eso-app", "secret-azure-kv-eso", "secret-additional-pull-secret")
            r, _ = self._roda(tmp, files, "hub")
            self.assertEqual(r.returncode, 0, r.stderr)
            self.assertIn("kv-de-outro-hub", r.stdout)
            self.assertIn("plataforma/operadores/eso/values.yaml", r.stdout)

    def test_hub_cofre_do_catalogo_igual_sem_aviso(self):
        with tempfile.TemporaryDirectory() as tmp:
            files = self._monta(tmp)
            self._eso_values(tmp, "kv-plat")
            self._estado(tmp, "eso-app", "secret-azure-kv-eso", "secret-additional-pull-secret")
            r, _ = self._roda(tmp, files, "hub")
            self.assertEqual(r.returncode, 0, r.stderr)
            self.assertNotIn("eso/values.yaml", r.stdout)

    def test_status_mostra_urls_e_login_do_oc(self):
        with tempfile.TemporaryDirectory() as tmp:
            files = self._monta(tmp)
            r, log = self._roda(tmp, files, "status")
            self.assertEqual(r.returncode, 0, r.stderr)
            self.assertIn("https://console-openshift-console.apps.teste.example.com", r.stdout)
            self.assertIn("oc login https://api.teste.example.com:443", r.stdout)
            self.assertIn("--exec-plugin oc-oidc", r.stdout)
            self.assertIn("login.microsoftonline.com/t-hub/v2.0", r.stdout)


if __name__ == "__main__":
    unittest.main()
