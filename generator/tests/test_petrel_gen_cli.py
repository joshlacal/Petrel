import contextlib
import io
import json
import os
import pathlib
import subprocess
import sys
import tempfile
import unittest
from unittest import mock


GENERATOR_DIR = pathlib.Path(__file__).resolve().parents[1]
REPO_ROOT = GENERATOR_DIR.parent
if str(GENERATOR_DIR) not in sys.path:
    sys.path.insert(0, str(GENERATOR_DIR))

import cli as cli_module
from cli import cli_main, derive_default_package_name


class PetrelGenCLITests(unittest.TestCase):
    def setUp(self):
        self._temp = tempfile.TemporaryDirectory()
        self.temp_root = pathlib.Path(self._temp.name)

    def tearDown(self):
        self._temp.cleanup()

    def _run_cli(self, argv, cwd=None, stdin_bytes=None):
        stdout_buf = io.StringIO()
        stderr_buf = io.StringIO()
        previous_cwd = os.getcwd()
        previous_stdin = sys.stdin
        try:
            if cwd is not None:
                os.chdir(cwd)
            if stdin_bytes is not None:
                text_wrapper = io.TextIOWrapper(io.BytesIO(stdin_bytes), encoding="utf-8")
                sys.stdin = text_wrapper
            with contextlib.redirect_stdout(stdout_buf), contextlib.redirect_stderr(stderr_buf):
                code = cli_main(argv)
        finally:
            sys.stdin = previous_stdin
            os.chdir(previous_cwd)
        return code, stdout_buf.getvalue(), stderr_buf.getvalue()

    def test_derive_default_package_name(self):
        self.assertEqual(derive_default_package_name("xyz.statusphere"), "PetrelStatusphere")
        self.assertEqual(derive_default_package_name("blue.moji"), "PetrelMoji")
        self.assertEqual(derive_default_package_name("com.example.notes"), "PetrelExampleNotes")

    def test_info_reports_bundled_core_lexicons(self):
        code, stdout, stderr = self._run_cli(["info", "--json"], cwd=self.temp_root)
        self.assertEqual(code, 0, stderr)
        info = json.loads(stdout)
        self.assertEqual(info["version"], "3.0.0")
        self.assertEqual(info["bundled_core_lexicons_token"], "@petrel/core-lexicons")
        self.assertGreaterEqual(info["bundled_core_lexicon_count"], 400)
        self.assertIn("blue", info["core_namespace_roots"])
        self.assertTrue(pathlib.Path(info["bundled_core_lexicons_dir"]).is_dir())

    def test_cold_developer_init_and_generate_outside_repo(self):
        project_dir = self.temp_root / "PetrelStatusphere"
        code, stdout, stderr = self._run_cli(
            [
                "init",
                "--namespace",
                "xyz.statusphere",
                "--name",
                "PetrelStatusphere",
                "--dir",
                str(project_dir),
            ],
            cwd=self.temp_root,
        )
        self.assertEqual(code, 0, stderr)
        self.assertIn("PetrelStatusphere", stdout)

        manifest_path = project_dir / "petrel-manifest.json"
        package_swift_path = project_dir / "Package.swift"
        sample_lexicon_path = project_dir / "lexicons" / "xyz" / "statusphere" / "status.json"
        self.assertTrue(manifest_path.is_file())
        self.assertTrue(package_swift_path.is_file())
        self.assertTrue(sample_lexicon_path.is_file())
        self.assertTrue((project_dir / "kotlin" / "build.gradle.kts").is_file())
        self.assertTrue((project_dir / "Makefile").is_file())

        manifest = json.loads(manifest_path.read_text(encoding="utf-8"))
        self.assertEqual(manifest["package"]["kind"], "overlay")
        self.assertEqual(manifest["package"]["name"], "PetrelStatusphere")
        self.assertEqual(manifest["package"]["core_namespace_roots"], ["blue"])
        self.assertEqual(manifest["lexicons"]["reference"], ["@petrel/core-lexicons"])

        package_swift = package_swift_path.read_text(encoding="utf-8")
        self.assertIn('.upToNextMinor(from: "3.0.0")', package_swift)
        self.assertIn(".swiftLanguageMode(.v6)", package_swift)
        self.assertNotIn("0.2.0", package_swift)
        expected_dependency_block = (
            "    dependencies: [\n"
            "        .package(\n"
            '            url: "https://github.com/joshlacal/Petrel.git",\n'
            '            .upToNextMinor(from: "3.0.0")\n'
            "        ),\n"
            "    ],\n"
        )
        self.assertIn(expected_dependency_block, package_swift)

        # Add an XRPC query referencing both the local record and bundled core com.atproto.repo.strongRef
        query_lexicon = {
            "lexicon": 1,
            "id": "xyz.statusphere.getStatuses",
            "defs": {
                "main": {
                    "type": "query",
                    "parameters": {
                        "type": "params",
                        "properties": {
                            "limit": {"type": "integer", "minimum": 1, "maximum": 100},
                            "cursor": {"type": "string"},
                        },
                    },
                    "output": {
                        "encoding": "application/json",
                        "schema": {
                            "type": "object",
                            "required": ["statuses"],
                            "properties": {
                                "statuses": {
                                    "type": "array",
                                    "items": {"type": "ref", "ref": "xyz.statusphere.status"},
                                },
                                "pinned": {
                                    "type": "ref",
                                    "ref": "com.atproto.repo.strongRef",
                                },
                            },
                        },
                    },
                }
            },
        }
        (project_dir / "lexicons" / "xyz" / "statusphere" / "getStatuses.json").write_text(
            json.dumps(query_lexicon, indent=2),
            encoding="utf-8",
        )

        # Verify scaffolded Makefile and manifest comment point Swift at petrel-lexgen
        makefile_text = (project_dir / "Makefile").read_text(encoding="utf-8")
        self.assertIn("petrel-lexgen --manifest $(MANIFEST)", makefile_text)
        self.assertIn("--language kotlin", makefile_text)
        self.assertIn("petrel-lexgen", manifest["$comment"])

        # Requesting Swift (explicitly or via default --language all when the
        # manifest declares a `swift` section) fails closed with guidance.
        for extra_args in (["--language", "swift"], []):
            swift_code, _, swift_err = self._run_cli(
                ["generate", "--manifest", "petrel-manifest.json", *extra_args],
                cwd=project_dir,
            )
            self.assertEqual(swift_code, 1)
            self.assertIn("petrel-gen-swift", swift_err)
            self.assertIn("petrel-lexgen", swift_err)

        # Generate Kotlin from inside the isolated external directory
        gen_code, _, gen_stderr = self._run_cli(
            ["generate", "--manifest", "petrel-manifest.json", "--language", "kotlin"],
            cwd=project_dir,
        )
        self.assertEqual(gen_code, 0, gen_stderr)
        self.assertEqual(gen_stderr, "")

        # Verify Kotlin overlay outputs
        kt_gen = (
            project_dir
            / "kotlin"
            / "src"
            / "main"
            / "kotlin"
            / "blue"
            / "catbird"
            / "petrel"
            / "generated"
        )
        kt_record = (
            kt_gen / "lexicons" / "xyz" / "statusphere" / "XyzStatusphereStatus.kt"
        ).read_text(encoding="utf-8")
        kt_query = (
            kt_gen / "lexicons" / "xyz" / "statusphere" / "XyzStatusphereGetStatuses.kt"
        ).read_text(encoding="utf-8")
        kt_namespaces = (
            kt_gen / "client" / "PetrelStatusphereNamespaces.kt"
        ).read_text(encoding="utf-8")

        self.assertIn("data class XyzStatusphereStatus(", kt_record)
        self.assertIn("val createdAt: ATProtocolDate", kt_record)
        self.assertIn("suspend fun XyzStatusphereNamespace.getStatuses(", kt_query)
        self.assertIn("data class XyzStatusphereGetStatusesParameters(", kt_query)
        self.assertIn("val ATProtoClient.xyz: XyzNamespace", kt_namespaces)

        # Verify --check succeeds when clean and fails when drifted
        chk_ok, _, chk_err = self._run_cli(
            ["generate", "--manifest", "petrel-manifest.json", "--language", "kotlin", "--check"],
            cwd=project_dir,
        )
        self.assertEqual(chk_ok, 0, chk_err)

        ns_file = kt_gen / "client" / "PetrelStatusphereNamespaces.kt"
        original_ns = ns_file.read_text(encoding="utf-8")
        ns_file.write_text(original_ns + "\n// local drift\n", encoding="utf-8")
        chk_fail, _, chk_fail_err = self._run_cli(
            ["generate", "--manifest", "petrel-manifest.json", "--language", "kotlin", "--check"],
            cwd=project_dir,
        )
        self.assertEqual(chk_fail, 1)
        self.assertIn("out of date", chk_fail_err)

    def test_generate_from_unrelated_cwd_resolves_manifest_directory(self):
        project_dir = self.temp_root / "nested" / "overlay-pkg"
        unrelated_cwd = self.temp_root / "elsewhere"
        unrelated_cwd.mkdir(parents=True)

        init_code, _, init_err = self._run_cli(
            ["init", "--namespace", "xyz.statusphere", "--dir", str(project_dir)],
            cwd=unrelated_cwd,
        )
        self.assertEqual(init_code, 0, init_err)

        gen_code, _, gen_err = self._run_cli(
            [
                "generate",
                "--manifest",
                str(project_dir / "petrel-manifest.json"),
                "--language",
                "kotlin",
            ],
            cwd=unrelated_cwd,
        )
        self.assertEqual(gen_code, 0, gen_err)
        self.assertTrue(
            (
                project_dir
                / "kotlin"
                / "src"
                / "main"
                / "kotlin"
                / "blue"
                / "catbird"
                / "petrel"
                / "generated"
                / "lexicons"
                / "xyz"
                / "statusphere"
                / "XyzStatusphereStatus.kt"
            ).is_file()
        )
        self.assertFalse((unrelated_cwd / "kotlin").exists())

    def test_generate_stdout_mode_does_not_write_to_disk(self):
        project_dir = self.temp_root / "stdout-overlay"
        self._run_cli(
            ["init", "--namespace", "xyz.statusphere", "--dir", str(project_dir)],
            cwd=self.temp_root,
        )
        code, stdout, stderr = self._run_cli(
            ["generate", "--manifest", "petrel-manifest.json", "--language", "kotlin", "--stdout"],
            cwd=project_dir,
        )
        self.assertEqual(code, 0, stderr)
        self.assertIn("// === [kotlin] lexicons/xyz/statusphere/XyzStatusphereStatus.kt ===", stdout)
        kt_gen = (
            project_dir
            / "kotlin"
            / "src"
            / "main"
            / "kotlin"
            / "blue"
            / "catbird"
            / "petrel"
            / "generated"
        )
        self.assertEqual(list(kt_gen.rglob("*.kt")) if kt_gen.exists() else [], [])

    def test_inspect_modes_and_stdin_and_validation(self):
        project_dir = self.temp_root / "inspect-overlay"
        self._run_cli(
            ["init", "--namespace", "xyz.statusphere", "--dir", str(project_dir)],
            cwd=self.temp_root,
        )
        lex_file = project_dir / "lexicons" / "xyz" / "statusphere" / "status.json"

        # Summary card
        code, summary_out, stderr = self._run_cli(["inspect", str(lex_file)], cwd=self.temp_root)
        self.assertEqual(code, 0, stderr)
        self.assertIn("xyz.statusphere.status", summary_out)
        self.assertIn("XyzStatusphereStatus", summary_out)
        self.assertIn("string (datetime)", summary_out)

        # JSON mode
        code, json_out, stderr = self._run_cli(
            ["inspect", str(lex_file), "--json", "--no-core-refs"],
            cwd=self.temp_root,
        )
        self.assertEqual(code, 0, stderr)
        parsed = json.loads(json_out)
        self.assertEqual(parsed["id"], "xyz.statusphere.status")
        self.assertEqual(parsed["primary_type"], "record")
        self.assertEqual(parsed["swift_symbol"], "XyzStatusphereStatus")

        # Pure Kotlin from stdin
        raw_bytes = lex_file.read_bytes()
        code, kt_out, stderr = self._run_cli(
            ["inspect", "-", "--language", "kotlin", "--overlay", "--no-core-refs"],
            cwd=self.temp_root,
            stdin_bytes=raw_bytes,
        )
        self.assertEqual(code, 0, stderr)
        self.assertIn("data class XyzStatusphereStatus", kt_out)

        # Swift inspect reports retirement cleanly
        swift_code, _, swift_err = self._run_cli(
            ["inspect", "-", "--language", "swift", "--overlay", "--no-core-refs"],
            cwd=self.temp_root,
            stdin_bytes=raw_bytes,
        )
        self.assertEqual(swift_code, 1)
        self.assertIn("petrel-gen-swift", swift_err)

        # Invalid schema rejected cleanly
        bad_code, _, bad_err = self._run_cli(
            ["inspect", "-", "--no-core-refs"],
            cwd=self.temp_root,
            stdin_bytes=b'{"lexicon": 2, "id": "bad"}',
        )
        self.assertNotEqual(bad_code, 0)
        self.assertIn("Expected '\"lexicon\": 1'", bad_err)

    def test_init_refuses_overwrite_without_force_and_run_py_accepts_bundled_token(self):
        project_dir = self.temp_root / "overwrite-guard"
        first_code, _, _ = self._run_cli(
            ["init", "--namespace", "xyz.statusphere", "--dir", str(project_dir)],
            cwd=self.temp_root,
        )
        self.assertEqual(first_code, 0)

        second_code, _, second_err = self._run_cli(
            ["init", "--namespace", "xyz.statusphere", "--dir", str(project_dir)],
            cwd=self.temp_root,
        )
        self.assertEqual(second_code, 1)
        self.assertIn("refusing to overwrite", second_err)

        forced_code, _, forced_err = self._run_cli(
            ["init", "--namespace", "xyz.statusphere", "--dir", str(project_dir), "--force"],
            cwd=self.temp_root,
        )
        self.assertEqual(forced_code, 0, forced_err)

        # Verify run.py resolves @petrel/core-lexicons for Kotlin
        result = subprocess.run(
            [
                sys.executable,
                str(REPO_ROOT / "run.py"),
                "--manifest",
                str(project_dir / "petrel-manifest.json"),
                "--language",
                "kotlin",
            ],
            cwd=str(project_dir),
            capture_output=True,
            text=True,
            check=False,
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertTrue(
            (
                project_dir
                / "kotlin"
                / "src"
                / "main"
                / "kotlin"
                / "blue"
                / "catbird"
                / "petrel"
                / "generated"
                / "client"
                / "PetrelStatusphereNamespaces.kt"
            ).is_file()
        )

    def test_generate_manifest_prefers_manifest_directory_over_sibling_overlay_cwd(self):
        pkg_a = self.temp_root / "pkg-alpha"
        pkg_b = self.temp_root / "pkg-beta"

        code_a, _, err_a = self._run_cli(
            ["init", "--namespace", "xyz.alpha", "--name", "PetrelAlpha", "--dir", str(pkg_a)],
            cwd=self.temp_root,
        )
        self.assertEqual(code_a, 0, err_a)
        code_b, _, err_b = self._run_cli(
            ["init", "--namespace", "xyz.beta", "--name", "PetrelBeta", "--dir", str(pkg_b)],
            cwd=self.temp_root,
        )
        self.assertEqual(code_b, 0, err_b)

        # Both pkg_a and pkg_b contain `lexicons/`. Running from pkg_a with --manifest
        # pointing at pkg_b must compile pkg_b's schemas into pkg_b without touching pkg_a.
        gen_code, _, gen_err = self._run_cli(
            [
                "generate",
                "--manifest",
                str(pkg_b / "petrel-manifest.json"),
                "--language",
                "kotlin",
            ],
            cwd=pkg_a,
        )
        self.assertEqual(gen_code, 0, gen_err)

        beta_generated = (
            pkg_b
            / "kotlin"
            / "src"
            / "main"
            / "kotlin"
            / "blue"
            / "catbird"
            / "petrel"
            / "generated"
            / "lexicons"
            / "xyz"
            / "beta"
            / "XyzBetaStatus.kt"
        )
        self.assertTrue(beta_generated.is_file())
        self.assertIn("data class XyzBetaStatus", beta_generated.read_text(encoding="utf-8"))
        pkg_a_kt_gen = (
            pkg_a
            / "kotlin"
            / "src"
            / "main"
            / "kotlin"
            / "blue"
            / "catbird"
            / "petrel"
            / "generated"
        )
        self.assertEqual(
            list(pkg_a_kt_gen.rglob("*.kt")) if pkg_a_kt_gen.exists() else [],
            [],
        )

        # Even if pkg_c's emit directory is missing, invoking its manifest from pkg_a
        # must stay anchored at pkg_c and never read pkg_a's lexicons/ or write into pkg_a.
        pkg_c = self.temp_root / "pkg-c"
        pkg_c.mkdir(parents=True)
        (pkg_c / "petrel-manifest.json").write_text(
            (pkg_b / "petrel-manifest.json").read_text(encoding="utf-8"),
            encoding="utf-8",
        )
        self._run_cli(
            ["generate", "--manifest", str(pkg_c / "petrel-manifest.json"), "--language", "kotlin"],
            cwd=pkg_a,
        )
        self.assertFalse(
            (
                pkg_c
                / "kotlin"
                / "src"
                / "main"
                / "kotlin"
                / "blue"
                / "catbird"
                / "petrel"
                / "generated"
                / "lexicons"
                / "xyz"
                / "alpha"
                / "XyzAlphaStatus.kt"
            ).exists()
        )

    def test_inspect_and_generate_stdout_keep_diagnostics_off_stdout_for_multi_def_schemas(self):
        feed_defs = REPO_ROOT / "generator" / "lexicons" / "app" / "bsky" / "feed" / "defs.json"
        self.assertTrue(feed_defs.is_file())

        # 1. `inspect --json` on a multi-def schema (with core refs enabled) must emit pure JSON
        #    and skip KotlinCodeGenerator entirely.
        with mock.patch.object(
            cli_module,
            "KotlinCodeGenerator",
            wraps=cli_module.KotlinCodeGenerator,
        ) as kt_spy:
            json_code, json_out, _ = self._run_cli(["inspect", str(feed_defs), "--json"])
            self.assertEqual(json_code, 0)
            self.assertEqual(kt_spy.call_count, 0)
            parsed = json.loads(json_out)
            self.assertEqual(parsed["id"], "app.bsky.feed.defs")
            self.assertEqual(parsed["primary_type"], "defs-only")
            self.assertIn("postView", parsed["definitions"])

        # 2. `inspect --language kotlin` must emit pure Kotlin source.
        kt_code, kt_out, _ = self._run_cli(
            ["inspect", str(feed_defs), "--language", "kotlin"]
        )
        self.assertEqual(kt_code, 0)
        self.assertNotIn("Processing def:", kt_out)
        self.assertNotIn("Loaded ", kt_out)
        self.assertTrue(kt_out.startswith("// Lexicon: 1, ID: app.bsky.feed.defs"))
        self.assertIn("object AppBskyFeedDefsDefs", kt_out)

        # 3. `generate --stdout --language kotlin` on a multi-def schema redirects diagnostics to stderr.
        pkg_dir = self.temp_root / "multi-def-stdout"
        self._run_cli(
            ["init", "--namespace", "xyz.multidef", "--name", "PetrelMultidef", "--dir", str(pkg_dir)],
            cwd=self.temp_root,
        )
        defs_schema = {
            "lexicon": 1,
            "id": "xyz.multidef.defs",
            "defs": {
                "badgeView": {
                    "type": "object",
                    "required": ["label"],
                    "properties": {
                        "label": {"type": "string"},
                        "kind": {"type": "string", "knownValues": ["gold", "silver"]},
                    },
                }
            },
        }
        (pkg_dir / "lexicons" / "xyz" / "multidef" / "defs.json").write_text(
            json.dumps(defs_schema, indent=2) + "\n",
            encoding="utf-8",
        )
        gen_out_code, gen_stdout, gen_stderr = self._run_cli(
            ["generate", "--manifest", "petrel-manifest.json", "--language", "kotlin", "--stdout"],
            cwd=pkg_dir,
        )
        self.assertEqual(gen_out_code, 0, gen_stderr)
        self.assertNotIn("Processing def:", gen_stdout)
        self.assertNotIn("Loaded ", gen_stdout)
        self.assertTrue(gen_stdout.startswith("// === [kotlin] "))

    def test_generate_stdout_and_check_are_mutually_exclusive(self):
        pkg_dir = self.temp_root / "mutually-exclusive"
        self._run_cli(
            ["init", "--namespace", "xyz.overrides", "--name", "PetrelOverrides", "--no-sample", "--dir", str(pkg_dir)],
            cwd=self.temp_root,
        )
        with self.assertRaises(SystemExit) as ctx:
            self._run_cli(
                ["generate", "--manifest", "petrel-manifest.json", "--stdout", "--check"],
                cwd=pkg_dir,
            )
        self.assertEqual(ctx.exception.code, 2)

    def test_app_intents_manifest_generate_check_and_stdout(self):
        intents_pkg = self.temp_root / "intents-pkg"
        manifests_dir = intents_pkg / "manifests"
        manifests_dir.mkdir(parents=True, exist_ok=True)
        (intents_pkg / "Package.swift").write_text("// swift-tools-version: 6.0\n", encoding="utf-8")

        # Symlink core lexicons at a relative path from `manifests_dir` (`../ref-lexicons`)
        # to verify both `lexicons.reference` and `swift.output` anchor at `manifest_path.parent`.
        os.symlink(REPO_ROOT / "generator" / "lexicons", intents_pkg / "ref-lexicons")

        starter = json.loads(
            (REPO_ROOT / "generator" / "manifests" / "app-intents-starter.json").read_text(
                encoding="utf-8"
            )
        )
        starter.pop("$comment", None)
        starter["package"] = {"kind": "app-intents", "name": "SampleAppIntents"}
        starter["lexicons"] = {"reference": ["../ref-lexicons"]}
        starter["swift"] = {"output": "../GeneratedIntents"}
        manifest_path = manifests_dir / "app-intents.json"
        manifest_path.write_text(json.dumps(starter, indent=2) + "\n", encoding="utf-8")

        unrelated_cwd = self.temp_root / "unrelated-intents-cwd"
        unrelated_cwd.mkdir(parents=True, exist_ok=True)

        # 1. Generate from an unrelated CWD -> writes under intents_pkg/GeneratedIntents.
        gen_code, _, gen_err = self._run_cli(
            ["generate", "--manifest", str(manifest_path)],
            cwd=unrelated_cwd,
        )
        self.assertEqual(gen_code, 0, gen_err)

        gen_root = intents_pkg / "GeneratedIntents"
        search_intent = gen_root / "Intents" / "SearchBlueskyProfilesIntent.swift"
        get_profile_intent = gen_root / "Intents" / "GetBlueskyProfileIntent.swift"
        profile_entity = gen_root / "Entities" / "ProfileEntity.swift"
        self.assertTrue(search_intent.is_file())
        self.assertTrue(get_profile_intent.is_file())
        self.assertTrue(profile_entity.is_file())
        self.assertTrue(
            search_intent.read_text(encoding="utf-8").startswith(
                "// GENERATED by app_intents_generator.py — DO NOT EDIT\n"
            )
        )
        self.assertFalse((unrelated_cwd / "GeneratedIntents").exists())

        # 2. `--check` from an unrelated CWD passes cleanly (even without SwiftFormat on PATH).
        with (
            mock.patch.dict(os.environ, {"PATH": ""}, clear=False),
            mock.patch.object(cli_module, "_candidate_release_tools_roots", return_value=[]),
        ):
            os.environ.pop("PETREL_SWIFTFORMAT", None)
            os.environ.pop("RELEASE_MINT", None)
            chk_code, chk_out, chk_err = self._run_cli(
                ["generate", "--manifest", str(manifest_path), "--check"],
                cwd=unrelated_cwd,
            )
        self.assertEqual(chk_code, 0, chk_err)
        self.assertIn("Generated outputs are up to date.", chk_out)

        # 3. `--stdout` from an unrelated CWD emits all curated App Intents & Entities.
        out_code, out_stdout, out_stderr = self._run_cli(
            ["generate", "--manifest", str(manifest_path), "--stdout"],
            cwd=unrelated_cwd,
        )
        self.assertEqual(out_code, 0, out_stderr)
        self.assertIn(
            "// === [swift] Intents/SearchBlueskyProfilesIntent.swift ===",
            out_stdout,
        )
        self.assertIn(
            "// === [swift] Entities/ProfileEntity.swift ===",
            out_stdout,
        )
        self.assertIn("// GENERATED by app_intents_generator.py — DO NOT EDIT", out_stdout)

        # 4. Mutating an AppIntent file triggers `[Swift modified]` without overwriting it.
        original_search = search_intent.read_text(encoding="utf-8")
        mutated_search = original_search + "\n// manual drift\n"
        search_intent.write_text(mutated_search, encoding="utf-8")
        mod_code, _, mod_err = self._run_cli(
            ["generate", "--manifest", str(manifest_path), "--check"],
            cwd=unrelated_cwd,
        )
        self.assertEqual(mod_code, 1)
        self.assertIn("[Swift modified]", mod_err)
        self.assertIn("SearchBlueskyProfilesIntent.swift", mod_err)
        self.assertEqual(search_intent.read_text(encoding="utf-8"), mutated_search)
        search_intent.write_text(original_search, encoding="utf-8")

        # 5. Deleting an AppIntent file triggers `[Swift missing]`.
        saved_get_profile = get_profile_intent.read_text(encoding="utf-8")
        get_profile_intent.unlink()
        miss_code, _, miss_err = self._run_cli(
            ["generate", "--manifest", str(manifest_path), "--check"],
            cwd=unrelated_cwd,
        )
        self.assertEqual(miss_code, 1)
        self.assertIn("[Swift missing]", miss_err)
        self.assertIn("GetBlueskyProfileIntent.swift", miss_err)
        get_profile_intent.write_text(saved_get_profile, encoding="utf-8")

        # 6. Stale file with `app_intents_generator.py` header triggers `[Swift stale]`,
        #    while `--language kotlin` fails cleanly.
        stale_file = gen_root / "Intents" / "ObsoleteIntent.swift"
        stale_file.write_text(
            "// GENERATED by app_intents_generator.py — DO NOT EDIT\n// Source: app.bsky.actor.defs\n",
            encoding="utf-8",
        )
        stale_code, _, stale_err = self._run_cli(
            ["generate", "--manifest", str(manifest_path), "--check"],
            cwd=unrelated_cwd,
        )
        self.assertEqual(stale_code, 1)
        self.assertIn("[Swift stale]", stale_err)
        self.assertIn("ObsoleteIntent.swift", stale_err)

        kt_code, _, kt_err = self._run_cli(
            ["generate", "--manifest", str(manifest_path), "--language", "kotlin", "--stdout"],
            cwd=unrelated_cwd,
        )
        self.assertEqual(kt_code, 1)
        self.assertIn("does not support --language kotlin", kt_err)

        # 7. Bundled lexicon tokens (`@petrel/core-lexicons` / `petrel:core`) work symmetrically
        #    across normal `generate`, `--check`, and `--stdout`, and non-object JSON manifests fail cleanly.
        bundled_starter = json.loads(manifest_path.read_text(encoding="utf-8"))
        bundled_starter["lexicons"] = {"reference": ["@petrel/core-lexicons"]}
        bundled_starter["swift"] = {"output": "../GeneratedBundledIntents"}
        bundled_manifest_path = manifests_dir / "bundled-app-intents.json"
        bundled_manifest_path.write_text(
            json.dumps(bundled_starter, indent=2) + "\n", encoding="utf-8"
        )
        b_gen_code, _, b_gen_err = self._run_cli(
            ["generate", "--manifest", str(bundled_manifest_path)],
            cwd=unrelated_cwd,
        )
        self.assertEqual(b_gen_code, 0, b_gen_err)
        b_chk_code, _, b_chk_err = self._run_cli(
            ["generate", "--manifest", str(bundled_manifest_path), "--check"],
            cwd=unrelated_cwd,
        )
        self.assertEqual(b_chk_code, 0, b_chk_err)
        b_out_code, b_out_stdout, b_out_err = self._run_cli(
            ["generate", "--manifest", str(bundled_manifest_path), "--stdout"],
            cwd=unrelated_cwd,
        )
        self.assertEqual(b_out_code, 0, b_out_err)
        self.assertIn(
            "// === [swift] Intents/SearchBlueskyProfilesIntent.swift ===",
            b_out_stdout,
        )

        non_dict_manifest = manifests_dir / "not-an-object.json"
        non_dict_manifest.write_text("[]\n", encoding="utf-8")
        nd_code, _, nd_err = self._run_cli(
            ["generate", "--manifest", str(non_dict_manifest)],
            cwd=unrelated_cwd,
        )
        self.assertEqual(nd_code, 1)
        self.assertIn("must be a JSON object", nd_err)

    def test_inspect_client_accessor_supports_arbitrary_nsid_depth(self):
        cases = [
            (
                "fm.example.alpha.feed.getPlay",
                {
                    "type": "query",
                    "output": {
                        "encoding": "application/json",
                        "schema": {"type": "object", "properties": {"ok": {"type": "boolean"}}},
                    },
                },
                "client.fm.example.alpha.feed.getPlay",
            ),
            (
                "com.example.getRoot",
                {
                    "type": "query",
                    "output": {
                        "encoding": "application/json",
                        "schema": {"type": "object", "properties": {"ok": {"type": "boolean"}}},
                    },
                },
                "client.com.example.getRoot",
            ),
            (
                "com.example.doAction",
                {
                    "type": "procedure",
                    "output": {
                        "encoding": "application/json",
                        "schema": {"type": "object", "properties": {"ok": {"type": "boolean"}}},
                    },
                },
                "client.com.example.doAction",
            ),
            (
                "fm.example.alpha.feed.play",
                {
                    "type": "record",
                    "key": "tid",
                    "record": {"type": "object", "properties": {"title": {"type": "string"}}},
                },
                "client.fm.example.alpha.feed",
            ),
            (
                "xyz.statusphere.status",
                {
                    "type": "record",
                    "key": "tid",
                    "record": {"type": "object", "properties": {"status": {"type": "string"}}},
                },
                "client.xyz.statusphere",
            ),
        ]

        for nsid, main_def, expected_accessor in cases:
            with self.subTest(nsid=nsid):
                payload = json.dumps({"lexicon": 1, "id": nsid, "defs": {"main": main_def}}).encode(
                    "utf-8"
                )
                code, stdout, stderr = self._run_cli(
                    ["inspect", "-", "--json", "--no-core-refs"],
                    stdin_bytes=payload,
                )
                self.assertEqual(code, 0, stderr)
                meta = json.loads(stdout)
                self.assertEqual(meta["client_accessor"], expected_accessor)

                sum_code, sum_out, sum_err = self._run_cli(
                    ["inspect", "-", "--no-core-refs"],
                    stdin_bytes=payload,
                )
                self.assertEqual(sum_code, 0, sum_err)
                self.assertIn(f"Client Path:     {expected_accessor}", sum_out)

    def test_sibling_overlay_manifest_resolves_cwd_instead_of_manifest_dir(self):
        petrel_dir = self.temp_root / "Petrel"
        overlay_dir = self.temp_root / "PetrelOverlay"
        petrel_dir.mkdir()
        (overlay_dir / "manifests").mkdir(parents=True)
        (overlay_dir / "lexicons" / "xyz" / "test").mkdir(parents=True)
        (overlay_dir / "lexicons" / "xyz" / "test" / "ping.json").write_text(
            json.dumps({"lexicon": 1, "id": "xyz.test.ping", "defs": {"main": {"type": "query"}}}),
            encoding="utf-8",
        )
        manifest_path = overlay_dir / "manifests" / "overlay.json"
        manifest_path.write_text(
            json.dumps({
                "package": {"kind": "overlay", "name": "PetrelOverlay"},
                "lexicons": {"emit": ["../PetrelOverlay/lexicons"], "reference": ["@petrel/core-lexicons"]},
                "rust": {
                    "output": "../PetrelOverlay/rust/src/generated",
                    "crate": "petrel_overlay",
                    "crate_path": "crate::generated",
                    "reference_crate": "petrel_api::generated",
                },
            }),
            encoding="utf-8",
        )
        code, _, stderr = self._run_cli(
            ["generate", "--manifest", "../PetrelOverlay/manifests/overlay.json", "--language", "rust"],
            cwd=petrel_dir,
        )
        self.assertEqual(code, 0, stderr)
        self.assertTrue((overlay_dir / "rust" / "src" / "generated" / "xyz" / "test" / "ping.rs").is_file())
        self.assertFalse((overlay_dir / "PetrelOverlay").exists())

        chk_code, _, chk_err = self._run_cli(
            ["generate", "--manifest", "../PetrelOverlay/manifests/overlay.json", "--language", "rust", "--check"],
            cwd=petrel_dir,
        )
        self.assertEqual(chk_code, 0, chk_err)


if __name__ == "__main__":
    unittest.main()
