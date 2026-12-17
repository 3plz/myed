"""Integration tests for the standalone Emergent editor."""
import fcntl
import os
from pathlib import Path
import pty
import select
import shutil
import signal
import struct
import subprocess
import tempfile
import termios
import time
import unittest

ED = Path(__file__).resolve().with_name("ed")


def run(commands, *args, cwd=None, editor=ED):
    return subprocess.run([editor, *args], input=commands, capture_output=True,
                          text=True, timeout=5, cwd=cwd)


class EditorTests(unittest.TestCase):
    def check(self, script, output, status=0):
        result = run(script)
        self.assertEqual((result.returncode, result.stdout), (status, output), result.stderr)

    def test_edit_moves_copies_undo(self):
        self.check("a\none\ntwo\nthree\n.\n1,2m3\n,n\n1t0\n1,2j\n,p\nu\n,p\nQ\n",
                   "1\tthree\n2\tone\n3\ttwo\nthreethree\none\ntwo\nthree\nthree\none\ntwo\n")

    def test_substitute_and_search(self):
        self.check("a\na12b33\nтекст\n.\n1s/[0-9]+/<&>/gp\n/текст/p\n?a<12?=\n1s/</X/2p\nQ\n",
                   "a<12>b<33>\nтекст\n1\na<12>bX33>\n")

    def test_zero_length_matches(self):
        self.check("a\nabc\n\n.\n,s/^/>/\n,s/$/!/\n,p\nQ\n", ">abc!\n>!\n")

    def test_global_and_undo(self):
        self.check("a\na1\nb\na2\n.\ng/^a/d\n,p\nu\nv/^a/n\nQ\n", "b\n2\tb\n")

    def test_invalid_address_and_dirty_exit(self):
        self.check("a\nx\n.\n8d\nh\n,p\nq\nh\nQ\n", "?\nInvalid address\nx\n?\nBuffer modified\n", 1)

    def test_list_change_and_insert(self):
        self.check("0i\na\tb\\c\n.\nl\n1c\nz\n.\n1p\n1i\nstart\n.\n,p\nQ\n",
                   "a\\tb\\\\c$\nz\nstart\nz\n")

    def test_file_roundtrip(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "in").write_bytes("раз\nдва".encode())
            result = run("f\n1w out\n2W out\n0r out\n,p\nwq saved\n", "in", cwd=root)
            self.assertEqual(result.returncode, 0, (result.stderr, result.stdout))
            self.assertEqual(result.stdout, "13\nin\n7\n7\n14\nраз\nдва\nраз\nдва\n28\n")
            self.assertEqual((root / "saved").read_bytes(), "раз\nдва\n".encode() * 2)

    def test_failed_edit_preserves_buffer(self):
        self.check("a\nkeep\n.\nE /no/such/emergent-ed-test-file\n,p\nQ\n", "?\nkeep\n", 1)

    def test_long_lines(self):
        line = "x" * 10000
        self.check(f"a\n{line}\n.\n1s/x$/y/\n1p\nQ\n", line[:-1] + "y\n")

    @unittest.skipUnless(shutil.which("ed"), "system ed unavailable")
    def test_against_system_editor(self):
        script = ("a\nred\nblue\ngreen\n.\n1,2t$\n1,2m4\n2,$n\n"
                  "1,$s/e/E/g\ng/E/p\n1,2d\nu\n,p\nQ\n")
        expected = run(script, "-s", editor=shutil.which("ed"))
        actual = run(script, "-s")
        self.assertEqual((actual.returncode, actual.stdout), (expected.returncode, expected.stdout))


class LineEditTests(unittest.TestCase):
    def run_pty(self, steps, cols=80, rows=24, term="xterm-256color"):
        master, slave = pty.openpty()
        fcntl.ioctl(slave, termios.TIOCSWINSZ, struct.pack("HHHH", rows, cols, 0, 0))
        orig_attrs = termios.tcgetattr(slave)
        env = os.environ.copy()
        if term is None:
            env.pop("TERM", None)
        else:
            env["TERM"] = term
        proc = subprocess.Popen(
            [str(ED), "-s"],
            stdin=slave, stdout=slave, stderr=slave,
            close_fds=True, env=env,
            preexec_fn=lambda: os.setpgid(0, 0),
        )
        out = bytearray()

        def drain(timeout=0.06):
            end = time.monotonic() + timeout
            while True:
                rem = end - time.monotonic()
                if rem <= 0:
                    break
                ready, _, _ = select.select([master], [], [], rem)
                if not ready:
                    break
                try:
                    chunk = os.read(master, 4096)
                    if not chunk:
                        break
                    out.extend(chunk)
                except OSError:
                    break

        drain(0.1)
        for item in steps:
            if callable(item):
                item(master, slave, proc, drain)
            elif isinstance(item, float):
                time.sleep(item)
                drain(0.05)
            else:
                os.write(master, item)
                drain(0.06)

        proc.wait(timeout=5)
        drain(0.1)
        after_attrs = termios.tcgetattr(slave)
        os.close(slave)
        os.close(master)
        self.assertEqual(after_attrs[0], orig_attrs[0])
        self.assertEqual(after_attrs[3], orig_attrs[3])
        return proc.returncode, out.decode("utf-8", errors="replace")

    def test_left_right_arrows_and_utf8(self):
        rc, out = self.run_pty([
            b"a\r",
            "привет".encode("utf-8"),
            b"\x1b[D\x1b[D\x1b[D",
            b"-",
            b"\x1b[C\x7f\x1b[F!\r",
            b"hello\x1bOD\x1bODX\r",
            b".\r",
            b"1,1p\x1b[D\x7f2\r",
            b"Q\r",
        ])
        self.assertEqual(rc, 0)
        self.assertIn("при-ет!\r\nhelXlo\r\n", out)

    def test_edit_existing_line_and_undo(self):
        rc, out = self.run_pty([
            b"a\r", "привет".encode(), b"\rsecond\r.\r",
            b"1C\r", b"\x1b[D\x1b[D!\r",
            b"1p\r", b"u\r", b"1p\r",
            b"2C\r", b"\x15\r", b"2n\r", b"Q\r",
        ])
        self.assertEqual(rc, 0)
        self.assertIn("прив!ет\r\n", out)
        self.assertIn("привет\r\n", out)
        self.assertIn("2\t\r\n", out)

    def test_edit_existing_line_rejects_range(self):
        rc, out = self.run_pty([
            b"a\rfirst\rsecond\r.\r", b"1,2C\r", b",p\r", b"Q\r",
        ])
        self.assertEqual(rc, 1)
        self.assertIn("?\r\n", out)
        self.assertIn("first\r\nsecond\r\n", out)

    def test_command_history_and_draft(self):
        rc, out = self.run_pty([
            b"a\r", b"history text\r", b".\r",
            b"1p\r", b"1n\r",
            b"\x1b[A\r",              # repeat 1n
            b"\x1b[A\x1b[A\x1b[A\r",  # reach 1p
            b"1\x1b[A\x1b[Bp\r",    # restore unfinished 1
            b"Q\r",
        ])
        self.assertEqual(rc, 0)
        self.assertEqual(out.count("1\thistory text\r\n"), 2)
        self.assertEqual(out.count("history text\r\n"), 5)

    def test_wrapped_line_and_emoji_editing(self):
        rc, out = self.run_pty([
            b"a\r",
            b"1234567890abcd",
            b"\x1b[D\x1b[D\x1b[D\x1b[D\x1b[D\x7fX",
            b"\x1b[D\x1b[D\r",
            ("aaaaaaaaa" + "😀").encode("utf-8"),
            b"\x1b[DZ\x1b[C!\r",
            b".\r",
            b"1,2p\r",
            b"Q\r",
        ], cols=10, rows=12)
        self.assertEqual(rc, 0)
        self.assertIn("12345678X0abcd\r\n", out)
        self.assertIn("aaaaaaaaaZ😀!\r\n", out)

    def test_shortcuts_escape_and_eof(self):
        rc, out = self.run_pty([
            b"a\r",
            b"\x1b[D\x1b", 0.1, b"hello",
            b"\x1b[A\x1b[B world foo",
            b"\x1b[1;5D\x1b[3~\x1b[1;5D\x17",
            b"\x01HI \x05\x1b[D\x1b[D\x0b\r",
            b"abcd\x1b[D\x1b[D\x04\r",
            b"\x04",
            b"1,2p\r",
            b"Q\r",
        ])
        self.assertEqual(rc, 0)
        self.assertIn("HI world \r\nabd\r\n", out)

    def test_ctrl_c_and_ctrl_z_restore_termios(self):
        rc_c, out_c = self.run_pty([b"hello\x1b[D\x03"])
        self.assertEqual(rc_c, -signal.SIGINT)
        self.assertIn("^C\r\n", out_c)

        def suspend_and_resume(master, slave, proc, drain):
            os.write(master, b"\x1a")
            stopped = False
            for _ in range(40):
                pid, status = os.waitpid(proc.pid, os.WUNTRACED | os.WNOHANG)
                if pid == proc.pid and os.WIFSTOPPED(status):
                    stopped = True
                    break
                time.sleep(0.05)
            self.assertTrue(stopped)
            attrs = termios.tcgetattr(slave)
            self.assertNotEqual(attrs[3] & termios.ICANON, 0)
            self.assertNotEqual(attrs[3] & termios.ECHO, 0)
            os.kill(proc.pid, signal.SIGCONT)
            drain(0.1)

        rc_z, out_z = self.run_pty([
            b"a\rhelo\x1b[D",
            suspend_and_resume,
            b"l\r.\r1p\rQ\r",
        ])
        self.assertEqual(rc_z, 0)
        self.assertIn("hello\r\n", out_z)

    def test_redirected_stdout_skips_ansi_sequences(self):
        master, slave = pty.openpty()
        env = os.environ.copy()
        env["TERM"] = "xterm-256color"
        with tempfile.NamedTemporaryFile() as tmp:
            proc = subprocess.Popen(
                [str(ED), "-s"],
                stdin=slave, stdout=tmp.fileno(), stderr=slave,
                close_fds=True, env=env,
                preexec_fn=lambda: os.setpgid(0, 0),
            )
            os.write(master, b"a\nplain\n.\n1p\nQ\n")
            proc.wait(timeout=5)
            os.close(slave)
            os.close(master)
            tmp.seek(0)
            data = tmp.read()
        self.assertEqual(proc.returncode, 0)
        self.assertNotIn(b"\x1b", data)
        self.assertIn(b"plain\n", data)


class ShellCommandTests(unittest.TestCase):
    def run_ed(self, commands, *args, env_extra=None):
        env = os.environ.copy()
        if env_extra:
            env.update(env_extra)
        return subprocess.run(
            [str(ED), *args], input=commands, capture_output=True,
            text=True, timeout=5, env=env,
        )

    def test_bash_execution_and_expansions(self):
        res = self.run_ed(
            "!if [[ -n $BASH_VERSION ]]; then echo bash_ok; fi\n"
            "!echo $ED_SHELL_TEST\n!!\n!! two\nQ\n",
            "-s",
            env_extra={"ED_SHELL_TEST": "xyz"},
        )
        self.assertEqual(res.returncode, 0, res.stderr)
        self.assertIn("bash_ok\n", res.stdout)
        self.assertIn("xyz\necho $ED_SHELL_TEST\nxyz\necho $ED_SHELL_TEST two\nxyz two\n", res.stdout)

        res_mark = self.run_ed("f notes.txt\n!echo % \\%\n!false\nQ\n")
        self.assertEqual(res_mark.returncode, 0, res_mark.stderr)
        self.assertIn("notes.txt\necho notes.txt %\nnotes.txt %\n!\n!\n", res_mark.stdout)

    def test_shell_command_errors(self):
        for script in ("!!\nQ\n", "!echo %\nQ\n", "1!echo hi\nQ\n"):
            res = self.run_ed(script, "-s")
            self.assertEqual(res.returncode, 1, script)
            self.assertIn("?\n", res.stdout, script)

    def test_pty_shell_command_edit_and_ctrl_c(self):
        master, slave = pty.openpty()
        orig_attrs = termios.tcgetattr(slave)
        env = os.environ.copy()
        env["TERM"] = "xterm-256color"

        def setup_ctty():
            os.setsid()
            fcntl.ioctl(0, termios.TIOCSCTTY, 0)

        proc = subprocess.Popen(
            [str(ED), "-s"],
            stdin=slave, stdout=slave, stderr=slave,
            close_fds=True, env=env,
            preexec_fn=setup_ctty,
        )
        out = bytearray()

        def drain(timeout=0.08):
            end = time.monotonic() + timeout
            while True:
                rem = end - time.monotonic()
                if rem <= 0:
                    break
                ready, _, _ = select.select([master], [], [], rem)
                if not ready:
                    break
                try:
                    chunk = os.read(master, 4096)
                    if not chunk:
                        break
                    out.extend(chunk)
                except OSError:
                    break

        drain(0.1)
        os.write(master, b"!echo helo\x1b[Dl\r")
        drain(0.15)
        os.write(master, b"!sleep 5\r")
        time.sleep(0.15)
        os.write(master, b"\x03")
        drain(0.2)
        os.write(master, b"!echo still_alive\rQ\r")
        drain(0.15)
        proc.wait(timeout=5)
        after_attrs = termios.tcgetattr(slave)
        os.close(slave)
        os.close(master)

        text = out.decode("utf-8", errors="replace")
        self.assertEqual(proc.returncode, 0)
        self.assertIn("hello\r\n", text)
        self.assertIn("still_alive\r\n", text)
        self.assertEqual(after_attrs[3], orig_attrs[3])


if __name__ == "__main__":
    unittest.main()
