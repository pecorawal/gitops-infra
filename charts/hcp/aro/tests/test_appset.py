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


if __name__ == "__main__":
    unittest.main()
