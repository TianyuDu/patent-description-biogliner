import csv
import hashlib
import io
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest
from unittest.mock import Mock, patch
import zipfile

import pyarrow as pa
import pyarrow.parquet as pq

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "code"))
import build_abstracts as abstracts
import score
from window_repair import compatible


def fixture(archive, rows, header=("patent_id", "patent_abstract")):
    data = io.StringIO(newline="")
    writer = csv.writer(data, delimiter="\t")
    writer.writerow(header)
    writer.writerows(rows)
    with zipfile.ZipFile(archive, "w") as z:
        z.writestr(abstracts.NAME[:-4], data.getvalue().encode("utf-8-sig"))


class AbstractTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.archive = self.root / abstracts.NAME
        self.roster = pa.table(dict(patent_id=["D003", "012", "P1", "5", "6"],
                                    grant_year=[1976, 1976, 2024, 2024, 2024]))

    def test_split_one_archive_and_preserve_verbatim_text(self):
        text = '  \u03b1\t"marker"\r\nsecond line  '
        fixture(self.archive, [("P1", text), ("other", "out"), ("D003", "grant"),
                               ("5", "  "), ("6", r"\N")])
        abstracts.split(self.archive, self.roster, self.root)
        first = pq.read_table(self.root/"1976.parquet").to_pylist()
        second = pq.read_table(self.root/"2024.parquet").to_pylist()
        self.assertEqual([(r["patent_id"], r["text_status"]) for r in first],
                         [("D003","ok"), ("012","absent")])
        self.assertEqual([r["text_status"] for r in second], ["ok","empty","empty"])
        self.assertEqual([r["description_text"] for r in second], [text, None, None])
        with self.assertRaisesRegex(ValueError, "checksum"):
            abstracts.fetch(self.archive)

    def test_bad_input_never_publishes_years(self):
        target = self.root/"abstracts"
        target.mkdir()
        self.addCleanup(os.chdir, Path.cwd())
        os.chdir(target)
        for rows, header, error in [
                ([("D003","a"), ("D003","b")], ("patent_id","patent_abstract"), "Duplicate"),
                ([], ("application_id","abstract"), "granted abstracts")]:
            archive = Path(abstracts.NAME)
            fixture(archive, rows, header)
            digest = "md5:" + hashlib.md5(archive.read_bytes()).hexdigest()
            with patch.object(abstracts,"CHECKSUM",digest), patch.object(abstracts,"verify",return_value=self.roster):
                with self.assertRaisesRegex(ValueError, error):
                    abstracts.main()
            self.assertFalse(Path("years").exists())

    def test_single_window_pilot_and_resume(self):
        self.addCleanup(os.chdir, Path.cwd())
        os.chdir(self.root)
        Path("years").mkdir()
        ids = [str(i) for i in range(768)]
        fixture(self.archive, [(pid, "This joint.") for pid in ids])
        abstracts.split(self.archive, pa.table(dict(patent_id=ids, grant_year=[1976]*len(ids))), Path("years"))
        model = Mock()
        model.data_processor.transformer_tokenizer.return_value = {"input_ids": [1,2,3]}
        model.batch_predict_entities.side_effect = lambda texts, labels, **kw: [
            [dict(start=5, end=10, text="joint", label=labels[0], score=.7)] for _ in texts]
        with patch.object(score, "load_pinned", return_value=model), \
             patch.object(score,"version",side_effect={"gliner":"0.2.28","transformers":"5.13.1",
                                                       "torch":"test","pyarrow":pa.__version__}.__getitem__), \
             patch.object(score.torch.cuda, "is_available", return_value=True), \
             patch.object(score.torch.cuda, "get_device_name", return_value="test"):
            score.main(1976,0,8,True)
            score.main(1976,0,8,True)
        pilot = json.loads(Path("pilot/1976/PASS.json").read_text())
        self.assertEqual(pilot["signature"]["text_field"], "patent_abstract")
        self.assertEqual(pilot["n"],12)
        self.assertEqual(model.batch_predict_entities.call_count,12)
        description = score.signature_for("1976.parquet", abstracts.CHECKSUM, True)
        self.assertFalse(compatible(description, pilot["signature"], score.OLD_HASHES))
        prior = dict(description,
                     runner_sha256="3a53dc1afd4a0fb64d818a203d6cdfb2ba714ee316bbbd3c3b25941e7972e346",
                     window_repair_sha256="334feb72fd70abfe38a4c212cf7d5b15a17aae9707bf2a70907223f51b76f36a")
        self.assertTrue(compatible(prior, description, score.OLD_HASHES))

    def test_sherlock_handoff(self):
        # A fresh child checkout uses the parent container but never its outputs.
        w = self.root/"followup"
        for path in ["container/bin",".venv/bin",".hf-cache","input","followup/input"]:
            (self.root/path).mkdir(parents=True)
        (self.root/"rocky9.sif").touch()
        (self.root/"input/zenodo_15062212.json").write_text("{}")
        (self.root/".venv/bin/python").symlink_to(sys.executable)
        (w/"scripts").symlink_to(ROOT/"scripts")
        for name, body in [("container/bin/python", 'echo "$*" >> python_calls'),
                           ("squeue", "exit 0"),
                           ("sbatch", 'echo "$*" >> calls\nwc -l < calls | tr -d " "')]:
            exe = self.root/name
            exe.write_text("#!/bin/sh\n"+body+"\n")
            exe.chmod(0o700)
        env = dict(PATH=str(self.root)+":"+os.environ["PATH"], MAX_GPUS="4")
        def launch(mode):
            subprocess.run(["bash","scripts/followup.sh",mode],cwd=w,env=env,check=True)
            calls = (w/"calls").read_text().splitlines()
            (w/"calls").unlink()
            return calls
        calls = launch("both")
        self.assertEqual(len(calls), 9)
        self.assertIn("--array=0,15-39%3",calls[0])
        self.assertTrue(calls[1].endswith("audit texts 120-319"))
        self.assertIn("--array=120-319%4",calls[3])
        self.assertTrue(calls[3].endswith("full 120-319"))
        self.assertTrue(calls[4].endswith("audit scores 120-319"))
        self.assertIn("--array=0-391%4",calls[7])
        for i, dependency in enumerate(["","1","1_0","2:3","4","5","6","7","8"]):
            if dependency:
                self.assertIn("--dependency=afterok:"+dependency+" ", calls[i])
            self.assertIn("--partition=owners", calls[i])
        self.assertIn("--gpu_cmode=shared", calls[3])
        self.assertIn("--gpus=1", calls[7])
        self.assertNotIn("--dependency=",launch("abstracts")[0])
        self.assertEqual(launch("descriptions"), calls[:5])
        self.assertFalse((self.root/"abstracts").exists())
        self.assertTrue((w/"abstracts/logs").is_dir())
        def worker(call, task):
            args = call.split("scripts/worker.sh ", 1)[1].split()
            subprocess.run(["bash","scripts/worker.sh",*args],cwd=w,check=True,
                env=dict(env, SLURM_ARRAY_TASK_ID=str(task), PYTHON=str(self.root/"container/bin/python")))
            return (w/"python_calls").read_text().splitlines()[-1]
        self.assertEqual(worker(calls[0], 30), "-u code/build_year.py 2006")
        for task in range(240,248):
            self.assertEqual(worker(calls[3], task), f"-u code/production.py {task} 120-319")
