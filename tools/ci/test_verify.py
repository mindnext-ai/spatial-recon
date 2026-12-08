#!/usr/bin/env python3
"""verify.py 的自测：对仓库副本注入已知缺陷，断言校验器必须报错。

没有这层的 CI 检查等于盖章机——只要校验器本身写错了，PR 永远绿。
每个用例只做一处最小破坏，断言 exit=1 且命中预期错误码。

运行：python3 tools/ci/test_verify.py
"""

import os
import re
import shutil
import subprocess
import sys
import tempfile
import unittest

HERE = os.path.dirname(os.path.abspath(__file__))
REPO = os.path.dirname(os.path.dirname(HERE))
VERIFY = os.path.join(HERE, "verify.py")

IGNORE = shutil.ignore_patterns(
    ".git", ".hvigor", ".cxx", "__pycache__", "oh_modules", "node_modules", "build", "*.hap"
)


def run_verify(root):
    proc = subprocess.run(
        [sys.executable, VERIFY, "--root", root],
        capture_output=True, text=True, encoding="utf-8", errors="replace",
    )
    return proc.returncode, proc.stdout + proc.stderr


class VerifyMutationTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.mkdtemp(prefix="sr-verify-")
        self.root = os.path.join(self.tmp, "repo")
        shutil.copytree(REPO, self.root, ignore=IGNORE)

    def tearDown(self):
        shutil.rmtree(self.tmp, ignore_errors=True)

    # ---- 基线：干净副本必须通过 ----
    def test_clean_tree_passes(self):
        code, out = run_verify(self.root)
        self.assertEqual(code, 0, f"干净副本不应报错：\n{out[-3000:]}")

    def _edit(self, rel, old, new, count=1):
        path = os.path.join(self.root, rel)
        with open(path, encoding="utf-8", newline="") as fh:
            text = fh.read()
        self.assertIn(old, text, f"用例前置条件失效：{rel} 里找不到预期片段")
        with open(path, "w", encoding="utf-8", newline="\n") as fh:
            fh.write(text.replace(old, new, count))

    def _assert_code(self, expected):
        code, out = run_verify(self.root)
        self.assertEqual(code, 1, f"应失败但通过了：\n{out[-2000:]}")
        self.assertIn(expected, out, f"没报出 {expected}：\n{out[-3000:]}")

    # ---- 1. 资源断链：删掉模块图标 ----
    def test_missing_media_resource(self):
        os.remove(os.path.join(self.root, "entry/src/main/resources/base/media/app_icon.png"))
        os.remove(os.path.join(self.root, "AppScope/resources/base/media/app_icon.png"))
        self._assert_code("RES002")

    # ---- 2. 页面未注册 ----
    def test_page_not_registered(self):
        self._edit(
            "entry/src/main/resources/base/profile/main_pages.json",
            '"pages/ViewerPage"', '"pages/ViewerPageX"',
        )
        self._assert_code("PAGE001")

    # ---- 3. 路由到未注册页面 ----
    def test_router_target_unregistered(self):
        self._edit(
            "entry/src/main/ets/pages/Index.ets",
            "url: 'pages/CapturePage'", "url: 'pages/GhostPage'",
        )
        self._assert_code("PAGE003")

    # ---- 4. 原生桥 d.ts 与 cpp 漂移 ----
    def test_native_contract_drift(self):
        self._edit(
            "entry/src/main/cpp/types/librecon/Index.d.ts",
            "export const saveResult", "export const saveResultRenamed",
        )
        code, out = run_verify(self.root)
        self.assertEqual(code, 1)
        self.assertTrue("NAPI003" in out or "NAPI004" in out, out[-2000:])

    # ---- 5. bundleName 与代码硬编码不一致 ----
    def test_bundle_name_mismatch(self):
        self._edit(
            "entry/src/main/ets/services/BackgroundRunService.ets",
            "bundleName: 'com.littletech.spatialrecon'",
            "bundleName: 'com.littletech.wrongname'",
        )
        self._assert_code("MAN002")

    # ---- 6. AppStorage 键未声明 ----
    def test_storage_key_without_init(self):
        # 把 SettingsStore 里所有 'bgRun' 改名，等价于「这个键没有任何初始化」
        path = os.path.join(self.root, "entry/src/main/ets/services/SettingsStore.ets")
        with open(path, encoding="utf-8", newline="") as fh:
            text = fh.read()
        with open(path, "w", encoding="utf-8", newline="\n") as fh:
            fh.write(text.replace("'bgRun'", "'bgRunRenamed'"))
        self._assert_code("STO001")

    # ---- 7. import 断链 ----
    def test_broken_import(self):
        self._edit(
            "entry/src/main/ets/pages/CapturePage.ets",
            "from '../services/WorksStore'", "from '../services/WorksStoreMissing'",
        )
        self._assert_code("IMP001")

    # ---- 8. 密钥误入库 ----
    def test_secret_leak(self):
        fake = "ghp_" + "Z" * 36
        path = os.path.join(self.root, "README.md")
        with open(path, "a", encoding="utf-8") as fh:
            fh.write(f"\n<!-- {fake} -->\n")
        self._assert_code("SEC001")

    # ---- 9. CRLF 行尾 ----
    def test_crlf_line_endings(self):
        path = os.path.join(self.root, "entry/src/main/ets/model/WorkItem.ets")
        with open(path, "rb") as fh:
            data = fh.read().replace(b"\n", b"\r\n")
        with open(path, "wb") as fh:
            fh.write(data)
        self._assert_code("TXT002")

    # ---- 10. JSON 语法错误 ----
    def test_broken_json(self):
        path = os.path.join(self.root, "entry/src/main/resources/base/element/color.json")
        with open(path, "w", encoding="utf-8") as fh:
            fh.write('{"color": [{"name": "start_window_background", }')
        self._assert_code("JSON001")

    # ---- 11. 历史上真实踩过的坑：npm 缓存但无 lockfile ----
    def test_npm_cache_without_lockfile(self):
        wf = os.path.join(self.root, ".github/workflows/ci.yml")
        with open(wf, encoding="utf-8") as fh:
            text = fh.read()
        extra = (
            "\n  legacy:\n    runs-on: ubuntu-latest\n    steps:\n"
            "      - uses: actions/setup-node@v4\n        with:\n"
            '          node-version: "20"\n          cache: "npm"\n'
            "      - run: npm ci\n"
        )
        with open(wf, "w", encoding="utf-8", newline="\n") as fh:
            fh.write(text + extra)
        self._assert_code("WF003")

    # ---- 12. SDK 版本钉死（只告警，不阻断） ----
    def test_compile_sdk_pin_warns(self):
        path = os.path.join(self.root, "build-profile.json5")
        with open(path, encoding="utf-8") as fh:
            text = fh.read()
        self.assertIn('"compatibleSdkVersion"', text)
        with open(path, "w", encoding="utf-8", newline="\n") as fh:
            fh.write(text.replace('"compatibleSdkVersion":"26.0.0",',
                                 '"compatibleSdkVersion":"26.0.0","compileSdkVersion":"26.0.0",'))
        code, out = run_verify(self.root)
        self.assertEqual(code, 0, out[-1500:])  # 警告不影响退出码
        self.assertIn("MAN014", out)

    # ---- 13. workflow 引用不存在的脚本 ----
    def test_workflow_missing_script(self):
        wf = os.path.join(self.root, ".github/workflows/ci.yml")
        with open(wf, encoding="utf-8") as fh:
            text = fh.read()
        extra = (
            "\n  probe:\n    runs-on: ubuntu-latest\n    steps:\n"
            "      - run: python3 tools/ci/definitely_missing.py\n"
        )
        with open(wf, "w", encoding="utf-8", newline="\n") as fh:
            fh.write(text + extra)
        self._assert_code("WF002")


if __name__ == "__main__":
    unittest.main(verbosity=2)
