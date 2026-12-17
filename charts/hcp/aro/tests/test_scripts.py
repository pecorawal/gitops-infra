"""Testes dos scripts do chart (files/*.sh): links no notebook e execução fora do Git."""
import os
import shutil
import subprocess
import tempfile
import unittest

AQUI = os.path.dirname(os.path.abspath(__file__))
CHART = os.path.dirname(AQUI)
RAIZ = os.path.dirname(os.path.dirname(os.path.dirname(CHART)))
FILES = os.path.join(CHART, "files")
STUBS = os.path.join(AQUI, "stubs")
SCRIPTS = ["lib-az.sh", "prereqs-azure.sh", "criar-cluster.sh"]

ENV_BASE = {
    "AZ_AUTO_UPDATE": "false", "LOCATION": "canadacentral", "CLUSTER_NAME": "teste",
    "CUSTOMER_RG_NAME": "rg-teste", "CUSTOMER_VNET_NAME": "vnet-teste", "VNET_CIDR": "10.0.0.0/16",
    "CUSTOMER_VNET_SUBNET1": "snet-workers", "WORKER_SUBNET_CIDR": "10.0.0.0/24",
    "CUSTOMER_VNET_INTEGRATION_SUBNET_NAME": "snet-integration", "INTEGRATION_SUBNET_CIDR": "10.0.1.0/24",
    "CUSTOMER_NSG": "nsg-teste", "KMS_ENABLED": "true", "KEYVAULT_NAME": "kv-teste",
    "KMS_KEY_NAME": "etcd", "CLUSTER_VERSION": "4.22", "CHANNEL_GROUP": "stable", "NP_NAME": "workers",
    "NP_VERSION": "", "NP_VM_SIZE": "Standard_D8s_v6", "NP_REPLICAS": "3", "HUB_CONTEXT": "hub",
}
OPERADORES_CP = ["CLUSTER_API_AZURE", "CONTROL_PLANE", "CLOUD_CONTROLLER_MANAGER", "INGRESS",
                 "DISK_CSI_DRIVER", "FILE_CSI_DRIVER", "IMAGE_REGISTRY", "CLOUD_NETWORK_CONFIG", "KMS"]
OPERADORES_DP = ["DISK_CSI_DRIVER", "FILE_CSI_DRIVER", "IMAGE_REGISTRY"]


def escreve_env(caminho, valores):
    with open(caminho, "w") as f:
        for k, v in valores.items():
            f.write(f'{k}="{v}"\n')


class TestScripts(unittest.TestCase):
    def test_symlinks_resolvem(self):
        for s in SCRIPTS:
            link = os.path.join(RAIZ, "devops", "aro-hcp", s)
            self.assertEqual(os.path.realpath(link), os.path.join(FILES, s), s)
            subprocess.run(["bash", "-n", link], check=True)

    def _roda(self, tmp, env_valores, args=("status",), venv_com_stub=False):
        copia = os.path.join(tmp, "files")
        shutil.copytree(FILES, copia)
        env_file = os.path.join(tmp, "aro-hcp.env")
        escreve_env(env_file, env_valores)
        saida = os.path.join(tmp, "saida")
        os.makedirs(saida)
        ids = {"SUBSCRIPTION_ID": "sub-1", "LOCATION": env_valores["LOCATION"], "SUBNET_ID": "/s",
               "VNET_INTEGRATION_SUBNET_ID": "/i", "NSG_ID": "/n", "SERVICE_MANAGED_IDENTITY_MI_ID": "/m",
               "KEYVAULT_NAME": "kv-teste", "KMS_KEY_NAME": "etcd", "KMS_KEY_VERSION": "v1"}
        ids.update({f"CP_{o}_MI_ID": "/m" for o in OPERADORES_CP})
        ids.update({f"DP_{o}_MI_ID": "/m" for o in OPERADORES_DP})
        escreve_env(os.path.join(saida, "teste.env"), ids)
        # Por padrão o az só existe no PATH (como na imagem do Job); com venv_com_stub o stub
        # fica só em $AZ_VENV/bin (como no notebook).
        venv = os.path.join(tmp, "venv")
        os.makedirs(os.path.join(venv, "bin"))
        path = os.environ["PATH"]
        if venv_com_stub:
            os.symlink(os.path.join(STUBS, "az"), os.path.join(venv, "bin", "az"))
        else:
            path = f"{STUBS}:{path}"
        env = {
            "PATH": path, "HOME": tmp,
            "ARO_HCP_ENV": env_file, "ARO_HCP_SAIDA_DIR": saida,
            "AZ_VENV": venv, "STUB_ACCOUNT_FAIL": "1",
            "STUB_LOG": os.path.join(tmp, "az.log"),
        }
        return subprocess.run(["bash", os.path.join(copia, "criar-cluster.sh"), *args],
                              cwd=tmp, env=env, capture_output=True, text=True)

    def test_fora_do_git_le_env_por_variavel(self):
        with tempfile.TemporaryDirectory() as tmp:
            r = self._roda(tmp, ENV_BASE)
            self.assertNotEqual(r.returncode, 0)
            self.assertIn("sem login no Azure", r.stderr)

    def test_az_so_no_path_e_encontrado(self):
        with tempfile.TemporaryDirectory() as tmp:
            r = self._roda(tmp, ENV_BASE)
            self.assertIn("sem login no Azure", r.stderr)
            self.assertNotIn("não consegui", r.stderr)

    def test_az_no_venv_e_encontrado(self):
        with tempfile.TemporaryDirectory() as tmp:
            r = self._roda(tmp, ENV_BASE, venv_com_stub=True)
            self.assertIn("sem login no Azure", r.stderr)

    def test_placeholder_recusado(self):
        with tempfile.TemporaryDirectory() as tmp:
            r = self._roda(tmp, {**ENV_BASE, "LOCATION": "PLACEHOLDER"})
            self.assertNotEqual(r.returncode, 0)
            self.assertIn("ainda tem PLACEHOLDER em: LOCATION", r.stderr)


if __name__ == "__main__":
    unittest.main()


class TestImagemDoJob(unittest.TestCase):
    # mcr.microsoft.com/azure-cli (Azure Linux 3) não traz awk: os scripts rodam nela.
    AUSENTES_NA_IMAGEM = ("awk", "gawk")

    def test_scripts_nao_usam_comandos_ausentes_na_imagem(self):
        import re
        for nome in sorted(os.listdir(FILES)):
            if not nome.endswith(".sh"):
                continue
            with open(os.path.join(FILES, nome)) as f:
                for n, linha in enumerate(f, 1):
                    codigo = linha.split("#", 1)[0] if linha.lstrip().startswith("#") else linha
                    for cmd in self.AUSENTES_NA_IMAGEM:
                        self.assertIsNone(re.search(r"(^|[|;&(\s])%s\s" % cmd, codigo),
                                          "%s:%d usa %s, ausente na imagem do Job" % (nome, n, cmd))


class TestKeyManagementMode(unittest.TestCase):
    # az >= 2.94.1 exige --key-management-mode no cluster create; o 2.94.0 não o conhece.
    def _flags(self, kmm):
        env = dict(os.environ, PATH=STUBS + ":" + os.environ["PATH"], STUB_KMM=kmm, AZ_BIN="az")
        # set -euo pipefail como em criar-cluster.sh
        r = subprocess.run(["bash", "-c", 'set -euo pipefail; source "$1"; flags_key_management_mode', "_",
                            os.path.join(FILES, "lib-az.sh")],
                           capture_output=True, text=True, env=env)
        self.assertEqual(r.returncode, 0, r.stderr)
        return r.stdout.split()

    def test_cli_nova_recebe_customer_managed(self):
        self.assertEqual(self._flags("1"), ["--key-management-mode", "CustomerManaged"])

    def test_cli_antiga_nao_recebe_a_opcao(self):
        self.assertEqual(self._flags("0"), [])

    def test_criar_cluster_usa_as_flags(self):
        with open(os.path.join(FILES, "criar-cluster.sh")) as f:
            self.assertIn("flags_key_management_mode", f.read())
