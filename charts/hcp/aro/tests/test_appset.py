"""Testes do ApplicationSet e do modelo de cluster."""
import os
import posixpath
import unittest

import yaml

from helpers import RAIZ, render_falha

APPSET = os.path.join(RAIZ, "bootstrap", "1-clusters", "raiz", "appset-aro-hcp.yaml")
MODELO = os.path.join(RAIZ, "clusters-aro-hcp", "modelo", "values.yaml")


def carrega():
    with open(APPSET) as f:
        return yaml.safe_load(f)


class TestAppSet(unittest.TestCase):
    def test_appset(self):
        a = carrega()
        self.assertEqual(a["kind"], "ApplicationSet")
        self.assertEqual(a["metadata"]["name"], "aro-hcp-clusters")
        gen = a["spec"]["generators"][0]["git"]
        self.assertEqual(gen["revision"], "devops")
        self.assertIn({"path": "clusters-aro-hcp/*/values.yaml"}, gen["files"])

    def test_exclui_modelo(self):
        gen = carrega()["spec"]["generators"][0]["git"]
        self.assertIn({"path": "clusters-aro-hcp/modelo/values.yaml", "exclude": True}, gen["files"])

    def test_revisao_e_chart(self):
        t = carrega()["spec"]["template"]
        self.assertEqual(t["spec"]["source"]["targetRevision"], "devops")
        self.assertEqual(t["spec"]["source"]["path"], "charts/hcp/aro")
        self.assertEqual(t["metadata"]["name"], "aro-hcp-{{path.basename}}")

    def test_sem_prune(self):
        auto = carrega()["spec"]["template"]["spec"]["syncPolicy"]["automated"]
        self.assertNotEqual(auto.get("prune"), True)

    def test_passa_o_nome_do_diretorio_ao_chart(self):
        helm = carrega()["spec"]["template"]["spec"]["source"]["helm"]
        self.assertIn({"name": "expectedClusterName", "value": "{{path.basename}}"}, helm["parameters"])

    def test_sync_so_do_que_esta_fora_de_sincronia(self):
        # sem ApplyOutOfSyncOnly, todo sync faria Replace dos Jobs (spec imutável): falha e loop
        opts = carrega()["spec"]["template"]["spec"]["syncPolicy"]["syncOptions"]
        self.assertIn("ApplyOutOfSyncOnly=true", opts)

    def test_value_files_resolve_para_o_values_do_cluster(self):
        src = carrega()["spec"]["template"]["spec"]["source"]
        vf = src["helm"]["valueFiles"][0].replace("{{path}}", "clusters-aro-hcp/x")
        resolvido = posixpath.normpath(posixpath.join(src["path"], vf))
        self.assertEqual(resolvido, "clusters-aro-hcp/x/values.yaml")


class TestModelo(unittest.TestCase):
    def test_modelo_renderiza(self):
        err = render_falha(MODELO)
        self.assertIn("ainda por preencher", err)
        self.assertIn("aroHcp.location", err)
        self.assertNotIn("caracteres invalidos", err)

    def test_modelo_sem_documento_extra(self):
        with open(MODELO) as f:
            self.assertFalse([l for l in f if l.rstrip() == "---"])


class TestReadme(unittest.TestCase):
    def _readme(self):
        with open(os.path.join(RAIZ, "charts", "hcp", "aro", "README.md")) as f:
            return f.read()

    def test_rodar_de_novo_descreve_force_replace_e_verificacao(self):
        txt = self._readme()
        sec = txt[txt.index("## Rodar de novo"):txt.index("## Limites conhecidos")]
        for trecho in ("ApplyOutOfSyncOnly=true", "Force=true,Replace=true", "argocd app sync aro-hcp-<cluster>"):
            self.assertIn(trecho, sec)

    def test_remocao_tira_a_application_antes_de_destruir(self):
        with open(os.path.join(RAIZ, "charts", "hcp", "aro", "README.md")) as f:
            txt = f.read()
        sec = txt[txt.index("## Remover um cluster"):]
        git_rm = sec.index("git rm -r clusters-aro-hcp/")
        app = sec.index("oc get application.argoproj.io aro-hcp-<c>")
        for destrutivo in ("az aro hcp cluster delete", "oc delete managedcluster"):
            self.assertLess(git_rm, sec.index(destrutivo), destrutivo)
            self.assertLess(app, sec.index(destrutivo), destrutivo)
        self.assertLess(git_rm, app)
        # espera o NotFound da Application antes de destruir
        self.assertIn("NotFound", sec[app:sec.index("az aro hcp cluster delete")])

    def test_remocao_descreve_o_finalizer(self):
        # Applications geradas por ApplicationSet têm resources-finalizer: removê-las cascateia
        with open(os.path.join(RAIZ, "charts", "hcp", "aro", "README.md")) as f:
            txt = f.read()
        sec = txt[txt.index("## Remover um cluster"):txt.index("## Testes")]
        self.assertNotRegex(sec, r"(?i)n[ãa]o\*{0,2} tem `?resources-finalizer")
        self.assertIn("resources-finalizer.argocd.argoproj.io", sec)
        for sobrevive in ("Namespace", "ManagedCluster", "KlusterletAddonConfig"):
            self.assertIn(sobrevive, sec)


if __name__ == "__main__":
    unittest.main()
