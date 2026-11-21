"""mcl-override-key-repair 契约测试。

锁定中和门覆盖键机制的全部关键要素（Shape A5）：
- 键名 hoursSinceDOD0Update / daysSinceQmaxUpdate，值恒 int 1
- 两域 com.apple.smartcharging.topoffprotection / com.apple.powerui.smartcharging
- 写入身份恒 mobile（su mobile -c defaults），root 身份写会落 /var/root 域
- 覆盖读取调用点：PowerUIBatteryMitigationManager initWithDefaultsDomain 的
  numberForPreferenceKey:inDomain:（固件侧，注释锁定防误删）
- 修复主路径为覆盖键序列（写→回读→重启 agent），旧时间戳机制降级为
  mcl_gate_repair_legacy 回退（默认关）
- 维持器兜底：覆盖模式开启且键缺失 → 自动补写并记录事件
- 还原/卸载路径删除键并清除维持标志
- 诊断双层状态：覆盖模式 与 真实 DOD0 年龄 并列，互不污染
"""
from pathlib import Path
import unittest


ROOT = Path(__file__).resolve().parents[1]
DAEMON_MM = ROOT / "ChargeLimiter" / "daemon.mm"
ADV_SETTINGS_M = ROOT / "ChargeLimiter" / "UIKit" / "Controllers" / "CLAdvancedSettingsViewController.m"
STRINGS_EN = ROOT / "ChargeLimiter" / "en.lproj" / "Localizable.strings"
STRINGS_ZH = ROOT / "ChargeLimiter" / "zh-Hans.lproj" / "Localizable.strings"


def function_body(source: str, signature: str) -> str:
    start = source.index(signature)
    brace = source.index("{", start)
    depth = 0
    for index in range(brace, len(source)):
        if source[index] == "{":
            depth += 1
        elif source[index] == "}":
            depth -= 1
            if depth == 0:
                return source[brace + 1:index]
    raise AssertionError(f"unterminated function: {signature}")


def braced_block(source: str, start: int) -> str:
    brace = source.index("{", start)
    depth = 0
    for index in range(brace, len(source)):
        if source[index] == "{":
            depth += 1
        elif source[index] == "}":
            depth -= 1
            if depth == 0:
                return source[brace + 1:index]
    raise AssertionError("unterminated block")


class GateOverrideKeyContractTests(unittest.TestCase):
    """覆盖键的键名、域、值、写入身份——机制的安全边界。"""

    @classmethod
    def setUpClass(cls):
        cls.daemon = DAEMON_MM.read_text()

    def test_key_names_exact(self):
        self.assertIn('return @[@"hoursSinceDOD0Update", @"daysSinceQmaxUpdate"];', self.daemon)

    def test_both_domains_written(self):
        body = function_body(self.daemon, "static NSArray<NSString*>* CLMCLGateOverrideDomains(void) {")
        self.assertIn('@"com.apple.smartcharging.topoffprotection"', body)
        self.assertIn('@"com.apple.powerui.smartcharging"', body)

    def test_value_always_int_one(self):
        body = function_body(self.daemon, "static BOOL CLMCLWriteGateOverrideKeys(NSMutableDictionary* detail) {")
        self.assertIn("write %@ %@ -int 1", body)
        self.assertNotIn("-int 0", body)
        self.assertNotIn("-float", body)
        self.assertNotIn("-bool", body)

    def test_write_identity_is_mobile(self):
        body = function_body(self.daemon, "static BOOL CLMCLWriteGateOverrideKeys(NSMutableDictionary* detail) {")
        self.assertIn('@[suPath, @"mobile", @"-c", writeCmd]', body)
        self.assertNotIn('@[suPath, @"root"', body)

    def test_readback_required_per_key(self):
        body = function_body(self.daemon, "static BOOL CLMCLWriteGateOverrideKeys(NSMutableDictionary* detail) {")
        self.assertIn("CLMCLGateOverrideReadKey(suPath, defPath, domain, key)", body)
        self.assertIn("back.unsignedIntegerValue == 1", body)

    def test_agent_restart_after_keys(self):
        body = function_body(self.daemon, "static BOOL CLMCLWriteGateOverrideKeys(NSMutableDictionary* detail) {")
        self.assertIn('@"PowerUIAgent"', body)
        self.assertIn("agent_restart_rc", body)
        # 重启必须在键写入全部成功之后（keys_ok 未通过直接 return NO）
        self.assertLess(body.index("keys_ok"), body.index('@"PowerUIAgent"'))

    def test_read_key_treats_only_literal_one_as_set(self):
        body = function_body(self.daemon, "static NSNumber* CLMCLGateOverrideReadKey(NSString* suPath, NSString* defPath,")
        self.assertIn('isEqualToString:@"1"', body)

    def test_firmware_read_call_site_locked_in_comment(self):
        # 覆盖键的固件语义来源必须留档，防止后人误判为无效键而删除。
        self.assertIn("initWithDefaultsDomain:", self.daemon)
        self.assertIn("0x20234f858", self.daemon)
        self.assertIn("0x202350e24", self.daemon)
        self.assertIn("numberForPreferenceKey:inDomain:", self.daemon)

    def test_zero_never_written(self):
        # 固件中 0 = 未启用覆盖；任何写入 0 的路径都会静默失效。
        for signature in ("static BOOL CLMCLWriteGateOverrideKeys(NSMutableDictionary* detail) {",):
            body = function_body(self.daemon, signature)
            self.assertNotIn('@"%@" + @" -int 0"', body)


class RepairPathContractTests(unittest.TestCase):
    """修复主路径 = 覆盖键序列；旧时间戳机制降级为默认关闭的回退。"""

    @classmethod
    def setUpClass(cls):
        cls.daemon = DAEMON_MM.read_text()

    def test_repair_uses_override_by_default(self):
        # 修复序列分支：非 legacy 即覆盖键路径——默认走进覆盖键。
        anchor = self.daemon.index("BOOL gateCleared = NO;")
        block = self.daemon[anchor:anchor + 2000]
        self.assertIn('!getLocalBool(@"mcl_gate_repair_legacy", NO)', block)
        self.assertIn("CLMCLWriteGateOverrideKeys(gateClearDetail)", block)

    def test_repair_sets_override_maintain_flag_on_success(self):
        anchor = self.daemon.index("BOOL gateCleared = NO;")
        block = self.daemon[anchor:anchor + 2000]
        self.assertIn('setLocalBool(@"mcl_gate_override", YES)', block)

    def test_legacy_timestamp_mechanism_gated_off_by_default(self):
        self.assertIn('getLocalBool(@"mcl_gate_repair_legacy", NO)', self.daemon)
        # 旧函数本体保留（回退路径调用它）
        self.assertIn("static BOOL CLMCLNeutralizeGateClear(NSMutableDictionary* detail) {", self.daemon)

    def test_repair_records_coordination_event(self):
        anchor = self.daemon.index("BOOL gateCleared = NO;")
        block = self.daemon[anchor:anchor + 2000]
        self.assertIn('@"mcl_repair_gate_cleared"', block)
        self.assertIn('@"override_keys"', block)


class MaintainHealContractTests(unittest.TestCase):
    """维持器兜底：覆盖模式开启且键缺失 → 自动补写并记录事件（AC2）。"""

    @classmethod
    def setUpClass(cls):
        cls.daemon = DAEMON_MM.read_text()

    def test_maintain_tick_checks_keys_when_override_on(self):
        tick = function_body(self.daemon, "static NSString* mclMaintainTick(void) {")
        self.assertIn('getLocalBool(@"mcl_gate_override", NO)', tick)
        self.assertIn("CLMCLGateOverrideKeysPresent()", tick)

    def test_missing_keys_rewritten_with_event(self):
        tick = function_body(self.daemon, "static NSString* mclMaintainTick(void) {")
        self.assertIn("CLMCLWriteGateOverrideKeys(overrideDetail)", tick)
        self.assertIn('@"mcl_override_keys_restored"', tick)
        self.assertIn('@"keys_missing"', tick)

    def test_key_presence_check_scans_primary_domain_only(self):
        body = function_body(self.daemon, "static BOOL CLMCLGateOverrideKeysPresent(void) {")
        self.assertIn("CLMCLGateOverrideDomains()[0]", body)
        self.assertIn("= 1;", body)


class RestoreRemovalContractTests(unittest.TestCase):
    """还原/卸载路径删除覆盖键并清除维持标志（AC4）。"""

    @classmethod
    def setUpClass(cls):
        cls.daemon = DAEMON_MM.read_text()

    def test_remove_helper_deletes_and_verifies_absence(self):
        body = function_body(self.daemon, "static BOOL CLMCLRemoveGateOverrideKeys(NSMutableDictionary* detail) {")
        self.assertIn("delete %@ %@", body)
        self.assertIn("BOOL gone = (back == nil);", body)
        self.assertIn("allOk = NO;", body)

    def test_reset_path_removes_keys_and_clears_flag(self):
        reset_body = function_body(self.daemon, "static void resetBatteryStatusWithContext(BOOL restoreRuntimeSideEffects, NSString* reason) {")
        self.assertIn("CLMCLRemoveGateOverrideKeys(overrideDetail)", reset_body)
        self.assertIn('setLocalBool(@"mcl_gate_override", NO)', reset_body)
        self.assertIn('@"mcl_override_keys_removed"', reset_body)

    def test_full_restore_path_removes_keys_and_clears_flag(self):
        restore_body = function_body(self.daemon, "static NSDictionary* performFullSmartChargeRestore(NSString* reason) {")
        self.assertIn("CLMCLRemoveGateOverrideKeys(overrideDetail)", restore_body)
        self.assertIn('setLocalBool(@"mcl_gate_override", NO)', restore_body)


class DiagnosticsContractTests(unittest.TestCase):
    """诊断双层状态：覆盖模式 与 真实 DOD0 年龄 并列，互不污染（AC3）。"""

    @classmethod
    def setUpClass(cls):
        cls.daemon = DAEMON_MM.read_text()
        cls.ui = ADV_SETTINGS_M.read_text()

    def test_diagnostics_report_carries_override_block(self):
        collect = function_body(self.daemon, "static NSDictionary* collectMCLDiagnosticsWithLayer3(NSDictionary* layer3Override, BOOL forceRefresh) {")
        self.assertIn('report[@"gate_override"] = CLMCLOverrideDiagnostics();', collect)

    def test_override_diagnostics_reports_enabled_keys_and_real_age(self):
        body = function_body(self.daemon, "static NSDictionary* CLMCLOverrideDiagnostics(void) {")
        self.assertIn('out[@"enabled"]', body)
        self.assertIn('out[@"keys_present"]', body)
        self.assertIn('out[@"real_dod0_age_days"]', body)
        # 真实年龄取磁盘真值（topoffprotection plist 的 lastDOD0Update）
        self.assertIn("lastDOD0Update", body)

    def test_ui_shows_override_row_and_dual_state(self):
        self.assertIn('key:@"mcl_gate_override"', self.ui)
        self.assertIn('CLL(@"生效中")', self.ui)
        self.assertIn('CLL(@"未启用")', self.ui)
        self.assertIn("覆盖模式生效中（真实空转", self.ui)

    def test_ui_gate_row_uses_override_branch_before_neutralized_text(self):
        # 覆盖生效时不得再展示「限制被中和」——门已旁路，该文案会撒谎。
        fn_start = self.ui.index("- (void)applyMCLDiagnosticsToLabels:")
        fn = self.ui[fn_start:self.ui.index("- (void)copyMCLDiagnosticsTapped:")]
        override_idx = fn.index("if (overrideActive) {")
        neutralized_idx = fn.index("BOOL neutralized = [gate[@\"will_neutralize\"] boolValue];")
        self.assertLess(override_idx, neutralized_idx)
        override_block = braced_block(fn, override_idx)
        self.assertIn("门已旁路", override_block)
        self.assertNotIn("限制被中和", override_block)


class LocalizationContractTests(unittest.TestCase):
    """新增用户可见文案双语齐备（AGENTS.md：en/zh 必须成对更新）。"""

    NEW_ZH_KEYS = [
        "中和门覆盖模式",
        "生效中",
        "覆盖模式生效中（门已旁路）",
        "覆盖模式生效中（真实空转 %.1f 天，门已旁路）",
    ]

    @classmethod
    def setUpClass(cls):
        cls.zh = STRINGS_ZH.read_text()
        cls.en = STRINGS_EN.read_text()

    def test_new_keys_present_in_both_languages(self):
        for key in self.NEW_ZH_KEYS:
            self.assertIn(f'"{key}" = "{key}";', self.zh)
            self.assertIn(f'"{key}" = ', self.en)


if __name__ == "__main__":
    unittest.main()
