"""Testes do Job importar: importar.sh (auto-import-secret no hub) e render do ManagedCluster/Job."""
import glob
import os
import shutil
import subprocess
import tempfile
import unittest

from helpers import render
from test_scripts import ENV_BASE, FILES, STUBS, escreve_env


def verifica_segredos_em_memoria(t, job, container):
    """kubeconfig/segredo temporários num emptyDir em memória: não sobram no disco do nó."""
    pod = job["spec"]["template"]["spec"]
    vols = {v["name"]: v for v in pod["volumes"]}
    t.assertEqual(vols["segredos"]["emptyDir"], {"medium": "Memory"})
    [c] = [x for x in pod["containers"] if x["name"] == container]
    t.assertIn({"name": "segredos", "mountPath": "/segredos"}, c["volumeMounts"])
    env = {e["name"]: e.get("value") for e in c["env"]}
    t.assertEqual(env["SEGREDOS_DIR"], "/segredos")

VALIDO = os.path.join(os.path.dirname(os.path.abspath(__file__)), "fixtures", "valido.yaml")
SEGREDO_SP = "s3gr3d0-teste"
KUBECONFIG_FALSO = "KUBECONFIG-FALSO"


class TestImportarScript(unittest.TestCase):
    def _roda(self, tmp, **extra):
        copia = os.path.join(tmp, "files")
        shutil.copytree(FILES, copia)
        env_file = os.path.join(tmp, "aro-hcp.env")
        escreve_env(env_file, ENV_BASE)
        tmpdir = os.path.join(tmp, "t")
        os.makedirs(tmpdir)
        segredos = os.path.join(tmp, "segredos")   # o emptyDir em memória do Job
        os.makedirs(segredos)
        env = {
            "PATH": f"{STUBS}:{os.environ['PATH']}", "HOME": tmp, "TMPDIR": tmpdir,
            "ARO_HCP_ENV": env_file, "STUB_LOG": os.path.join(tmp, "az.log"), "STUB_DIR": tmp,
            "SEGREDOS_DIR": segredos,
            "AZURE_TENANT_ID": "t-hub", "PLATAFORMA_TENANT_ID": "t-hub",
            "AZURE_SUBSCRIPTION_ID": "sub-1", "AZURE_CLIENT_ID": "client-id-stub",
            "AZURE_CLIENT_SECRET": SEGREDO_SP,
            # um KUBECONFIG perdido no ambiente não pode redirecionar as chamadas ao hub
            "KUBECONFIG": os.path.join(tmp, "kubeconfig-perdido"),
        }
        env.update(extra)
        r = subprocess.run(["bash", os.path.join(copia, "importar.sh")], cwd=tmp, env=env,
                           capture_output=True, text=True)
        caminho = os.path.join(tmp, "az.log")
        log = ""
        if os.path.exists(caminho):
            with open(caminho) as f:
                log = f.read()
        self.assertEqual(os.listdir(tmpdir), [], "nada pode ir para o TMPDIR do container")
        return r, log, segredos

    def test_importa(self):
        with tempfile.TemporaryDirectory() as tmp:
            r, log, tmpdir = self._roda(tmp)
            self.assertEqual(r.returncode, 0, r.stderr)
            self.assertIn("oc get managedcluster teste", log)
            self.assertIn("request-credential", log)
            rc = next(l for l in log.splitlines() if "request-credential" in l)
            self.assertIn("--file " + tmpdir + os.sep, rc)   # kubeconfig no emptyDir em memória
            create = next(l for l in log.splitlines() if "create secret generic" in l)
            self.assertIn("create secret generic auto-import-secret -n teste", create)
            self.assertIn("--from-file=kubeconfig=", create)
            self.assertIn("--from-literal=autoImportRetry=5", create)
            self.assertIn("--dry-run=client", create)
            self.assertIn("oc apply --server-side --force-conflicts -f -", log)
            # o kubeconfig só trafega pelo pipe: nem stdout, nem stderr, nem argv/log
            for saida in (r.stdout, r.stderr):
                self.assertNotIn(KUBECONFIG_FALSO, saida)
                self.assertNotIn(SEGREDO_SP, saida)
            self.assertNotIn(KUBECONFIG_FALSO, log)   # nem em argv do oc/az
            with open(os.path.join(tmp, "oc-from-file-kubeconfig")) as f:
                self.assertIn(KUBECONFIG_FALSO, f.read())   # o oc leu o arquivo
            self.assertEqual(os.listdir(tmpdir), [])         # arquivo temporário apagado

    def test_chamadas_ao_hub_sem_kubeconfig(self):
        with tempfile.TemporaryDirectory() as tmp:
            r, _, _ = self._roda(tmp)
            self.assertEqual(r.returncode, 0, r.stderr)
            with open(os.path.join(tmp, "oc-hub")) as f:
                hub = f.read().splitlines()
            self.assertEqual(len(hub), 3)  # get, create, apply
            self.assertTrue(all(l == "KUBECONFIG=" for l in hub), hub)

    def test_ja_importado(self):
        with tempfile.TemporaryDirectory() as tmp:
            r, log, tmpdir = self._roda(tmp, STUB_OC_MC_AVAILABLE="1")
            self.assertEqual(r.returncode, 0, r.stderr)
            self.assertIn("já importado", r.stdout)
            self.assertFalse([l for l in log.splitlines() if l.startswith("az ")])
            self.assertNotIn("create secret", log)

    def test_outro_tenant_recusado(self):
        with tempfile.TemporaryDirectory() as tmp:
            r, log, _ = self._roda(tmp, AZURE_TENANT_ID="t-outro")
            self.assertEqual(r.returncode, 2)
            self.assertNotIn("request-credential", log)
            self.assertNotIn("create secret", log)

    def test_apply_falha_nao_vaza_kubeconfig(self):
        # o stub ecoa o corpo do patch no stderr, como o kubectl: nada disso pode sair do script
        with tempfile.TemporaryDirectory() as tmp:
            r, log, _ = self._roda(tmp, STUB_OC_APPLY_FALHA="1")
            self.assertNotEqual(r.returncode, 0)
            self.assertIn("não consegui aplicar o auto-import-secret", r.stderr)
            for saida in (r.stdout, r.stderr):
                self.assertNotIn(KUBECONFIG_FALSO, saida)
                self.assertNotIn("patch:", saida)
            self.assertIn("oc apply --server-side --force-conflicts -f -", log)

    def test_falha_do_az_nao_deixa_arquivo(self):
        with tempfile.TemporaryDirectory() as tmp:
            r, log, tmpdir = self._roda(tmp, STUB_OC_APPLY_FALHA="1")
            self.assertNotEqual(r.returncode, 0)
            self.assertNotIn(KUBECONFIG_FALSO, r.stdout + r.stderr)
            self.assertEqual(os.listdir(tmpdir), [])


class TestImportarRender(unittest.TestCase):
    def _por_kind(self, kind, *sets):
        return [d for d in render(VALIDO, *sets) if d["kind"] == kind]

    def test_managedcluster_padrao(self):
        [mc] = self._por_kind("ManagedCluster")
        self.assertEqual(mc["metadata"]["name"], "teste-aro")
        ann = mc["metadata"]["annotations"]
        self.assertEqual(ann["argocd.argoproj.io/sync-wave"], "25")
        self.assertEqual(ann["argocd.argoproj.io/sync-options"], "Prune=false,Delete=false")
        lab = mc["metadata"]["labels"]
        self.assertEqual(lab["cluster.open-cluster-management.io/clusterset"], "non-pro")
        self.assertEqual(lab["apps.open-cluster-management.io/replicate-to-argocd"], "true")
        self.assertEqual(lab["cloud"], "Azure")
        self.assertEqual(lab["env"], "dev")
        self.assertEqual(lab["vendor"], "OpenShift")
        self.assertEqual(lab["criticality"], "high")
        self.assertIs(mc["spec"]["hubAcceptsClient"], True)

    def test_clusterset_pro(self):
        [mc] = self._por_kind("ManagedCluster", "acm.clusterSet=pro")
        self.assertEqual(mc["metadata"]["labels"]["cluster.open-cluster-management.io/clusterset"], "pro")

    def test_clusterset_vazio_cai_no_padrao(self):
        [mc] = self._por_kind("ManagedCluster", "acm.clusterSet=")
        self.assertEqual(mc["metadata"]["labels"]["cluster.open-cluster-management.io/clusterset"], "non-pro")

    def test_labels_do_values_mescladas_e_estruturais_vencem(self):
        [mc] = self._por_kind(
            "ManagedCluster", "environment=hml", "acm.labels.time=pagamentos",
            "acm.labels.env=outro", "acm.labels.cloud=AWS",
            "acm.labels.cluster\\.open-cluster-management\\.io/clusterset=errado")
        lab = mc["metadata"]["labels"]
        self.assertEqual(lab["time"], "pagamentos")
        self.assertEqual(lab["env"], "hml")
        self.assertEqual(lab["cloud"], "Azure")
        self.assertEqual(lab["cluster.open-cluster-management.io/clusterset"], "non-pro")

    def test_addons(self):
        [k] = self._por_kind("KlusterletAddonConfig", "acm.addons.searchCollector=false")
        self.assertEqual(k["metadata"]["namespace"], "teste-aro")
        ann = k["metadata"]["annotations"]
        self.assertEqual(ann["argocd.argoproj.io/sync-wave"], "25")
        self.assertEqual(ann["argocd.argoproj.io/sync-options"], "Prune=false,Delete=false")
        self.assertEqual(k["spec"]["clusterName"], "teste-aro")
        self.assertIs(k["spec"]["searchCollector"]["enabled"], False)
        for a in ("applicationManager", "policyController", "certPolicyController"):
            self.assertIs(k["spec"][a]["enabled"], True)

    def _job(self, *sets):
        return [d for d in self._por_kind("Job", *sets) if d["metadata"]["name"] == "aro-hcp-teste-aro-importar"]

    def test_job_render(self):
        [job] = self._job()
        ann = job["metadata"]["annotations"]
        self.assertEqual(ann["argocd.argoproj.io/sync-wave"], "30")
        self.assertEqual(ann["argocd.argoproj.io/sync-options"], "Force=true,Replace=true")
        self.assertEqual(job["spec"]["backoffLimit"], 1)
        self.assertEqual(job["spec"]["activeDeadlineSeconds"], 7200)
        pod = job["spec"]["template"]["spec"]
        self.assertEqual(pod["serviceAccountName"], "aro-hcp-teste-aro")
        c = pod["containers"][0]
        self.assertIn("/scripts/importar.sh", " ".join(c["command"]))
        self.assertEqual(c["envFrom"][0]["secretRef"]["name"], "azure-sp")
        env = {e["name"]: e.get("value") for e in c["env"]}
        self.assertEqual(env["ARO_HCP_ENV"], "/scripts/aro-hcp.env")
        self.assertEqual(env["PLATAFORMA_TENANT_ID"], "11111111-1111-1111-1111-111111111111")
        for cont in [pod["initContainers"][0], c]:
            sc = cont["securityContext"]
            self.assertIs(sc["allowPrivilegeEscalation"], False)
            self.assertEqual(sc["capabilities"]["drop"], ["ALL"])
            self.assertIs(sc["runAsNonRoot"], True)

    def test_job_segredos_em_memoria(self):
        [job] = self._job()
        verifica_segredos_em_memoria(self, job, "importar")

    def test_job_existe_sem_entra_id(self):
        self.assertEqual(len(self._job("entraId.enabled=false")), 1)


if __name__ == "__main__":
    unittest.main()
