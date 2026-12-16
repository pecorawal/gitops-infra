"""Auxiliares dos testes de render: helm template + parse, e captura de falha."""
import os
import subprocess

import yaml

AQUI = os.path.dirname(os.path.abspath(__file__))
CHART = os.path.dirname(AQUI)
RAIZ = os.path.dirname(os.path.dirname(os.path.dirname(CHART)))
FIXTURES = os.path.join(AQUI, "fixtures")


def _cmd(values_file, sets):
    cmd = ["helm", "template", "t", CHART, "-f", values_file]
    for s in sets:
        cmd += ["--set", s]
    return cmd


def render(values_file, *sets):
    r = subprocess.run(_cmd(values_file, sets), capture_output=True, text=True)
    if r.returncode != 0:
        raise AssertionError("helm template falhou:\n" + r.stderr)
    return [d for d in yaml.safe_load_all(r.stdout) if d]


def render_falha(values_file, *sets):
    r = subprocess.run(_cmd(values_file, sets), capture_output=True, text=True)
    if r.returncode == 0:
        raise AssertionError("helm template deveria falhar e passou")
    return r.stderr
