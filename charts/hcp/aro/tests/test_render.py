"""Testes do render do chart: values, validação e aro-hcp.env gerado."""
import glob
import os
import re
import unittest

from helpers import CHART, FIXTURES, RAIZ, render, render_falha

VALIDO = os.path.join(FIXTURES, "valido.yaml")
EXEMPLO = os.path.join(RAIZ, "devops", "aro-hcp", "aro-hcp.env.example")


def vars_do_exemplo():
    with open(EXEMPLO) as f:
        return set(re.findall(r"^([A-Z][A-Z0-9_]*)=", f.read(), re.M))


def env_gerado(*sets):
    docs = render(VALIDO, *sets)
    cm = next(d for d in docs if d["kind"] == "ConfigMap")
    return cm["data"]["aro-hcp.env"]


class TestRender(unittest.TestCase):
    def test_env_gerado(self):
        env = env_gerado()
        self.assertIn('CLUSTER_NAME="teste-aro"', env)
        self.assertIn('KMS_ENABLED="true"', env)
        self.assertIn('AZ_AUTO_UPDATE="false"', env)
        self.assertNotIn("PLACEHOLDER", env)
        nomes = set(re.findall(r"^([A-Z][A-Z0-9_]*)=", env, re.M))
        self.assertEqual(nomes, vars_do_exemplo())

    def test_nomes_derivados(self):
        env = env_gerado()
        self.assertIn('CUSTOMER_RG_NAME="rg-teste-aro"', env)
        self.assertIn('CUSTOMER_VNET_NAME="vnet-teste-aro"', env)
        self.assertIn('CUSTOMER_NSG="nsg-teste-aro"', env)
        self.assertIn('KEYVAULT_NAME="kv-teste-aro"', env)

    def test_configmap_scripts(self):
        docs = render(VALIDO)
        cm = next(d for d in docs if d["kind"] == "ConfigMap")
        self.assertEqual(cm["metadata"]["name"], "aro-hcp-teste-aro")
        for s in ["lib-az.sh", "prereqs-azure.sh", "criar-cluster.sh"]:
            self.assertIn(s, cm["data"])
        esperadas = {"aro-hcp.env"} | {os.path.basename(f) for f in glob.glob(os.path.join(CHART, "files", "*.sh"))}
        self.assertEqual(set(cm["data"]), esperadas)

    def test_falha_placeholder(self):
        err = render_falha(VALIDO, "aroHcp.location=<AZURE_REGION>")
        self.assertIn("aroHcp.location", err)

    def test_placeholder_e_reportado_antes_da_allowlist(self):
        err = render_falha(VALIDO, "aroHcp.location=<AZURE_REGION>", "clusterName=<NOME>")
        self.assertIn("ainda por preencher", err)
        self.assertIn("aroHcp.location", err)
        self.assertIn("clusterName", err)
        self.assertNotIn("caracteres invalidos", err)

    def test_falha_kms_desligado(self):
        err = render_falha(VALIDO, "aroHcp.kms.enabled=false")
        self.assertIn("kms", err)

    def test_falha_sem_credentials(self):
        err = render_falha(VALIDO, "azure.credentials=")
        self.assertIn("azure.credentials", err)

    def test_falha_diretorio_diferente_do_clustername(self):
        # cp -r clusters-aro-hcp/a clusters-aro-hcp/b sem editar clusterName: duas Applications no mesmo cluster
        err = render_falha(VALIDO, "expectedClusterName=outro")
        self.assertIn("outro", err)
        self.assertIn("teste-aro", err)
        self.assertIn("expectedClusterName", err)

    def test_diretorio_igual_ao_clustername_passa(self):
        render(VALIDO, "expectedClusterName=teste-aro")

    def test_falha_sem_clustername(self):
        err = render_falha(VALIDO, "clusterName=")
        self.assertIn("clusterName", err)

    def test_falha_injecao_shell(self):
        for valor in ["$(id)", 'a"b', "`id`", "$HOME"]:
            err = render_falha(VALIDO, "aroHcp.nodePool.vmSize=" + valor)
            self.assertIn("aroHcp.nodePool.vmSize", err, valor)

    def test_falha_injecao_outros_campos(self):
        err = render_falha(VALIDO, "aroHcp.vnet.cidr=10.0.0.0/16;id")
        self.assertIn("aroHcp.vnet.cidr", err)

    def test_valores_legitimos_passam(self):
        env = env_gerado("aroHcp.nodePool.version=4.22.1", "aroHcp.nodePool.replicas=5")
        self.assertIn('NP_VERSION="4.22.1"', env)
        self.assertIn('NP_REPLICAS="5"', env)
        self.assertIn('NP_VM_SIZE="Standard_D8s_v6"', env)

    def test_falha_clustername_invalido(self):
        for nome in ["Meu_Cluster", "-a", "a.b"]:
            err = render_falha(VALIDO, "clusterName=" + nome)
            self.assertIn("clusterName", err, nome)

    def test_falha_placeholder_em_lista(self):
        err = render_falha(VALIDO, "entraId.admins[0]=<ADMIN>")
        self.assertIn("entraId.admins[0]", err)

    def test_namespace_label(self):
        ns = next(d for d in render(VALIDO) if d["kind"] == "Namespace")
        self.assertEqual(ns["metadata"]["name"], "teste-aro")
        self.assertEqual(ns["metadata"]["labels"]["hcp.gitops/cluster"], "true")


if __name__ == "__main__":
    unittest.main()
