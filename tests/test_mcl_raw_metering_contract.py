from pathlib import Path
import unittest


ROOT = Path(__file__).resolve().parents[1]
DAEMON_MM = ROOT / "ChargeLimiter" / "daemon.mm"
API_CLIENT_H = ROOT / "ChargeLimiter" / "UIKit" / "CLAPIClient.h"
API_CLIENT_M = ROOT / "ChargeLimiter" / "UIKit" / "CLAPIClient.m"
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


class MCLRawMeteringContractTests(unittest.TestCase):
    """mcl-raw-metering：只读原始计量采样（BatteryData/BatteryFCCData 白名单字段 + 服务身份 +
    PowerUI 偏好快照）。任何写入、进程重启或静默降级都应被这些断言拒绝。"""

    @classmethod
    def setUpClass(cls):
        cls.daemon = DAEMON_MM.read_text()
        cls.adv = ADV_SETTINGS_M.read_text()

    def _metering_functions(self):
        return [
            function_body(self.daemon, "static NSDictionary* CLRawMeteringEncodeValue(id value) {"),
            function_body(self.daemon, "static NSDictionary* CLRawMeteringField(NSString* field, id rawValue) {"),
            function_body(self.daemon, "static NSDictionary* CLRawMeteringServiceSnapshot(io_service_t serv) {"),
            function_body(self.daemon, "static NSDictionary* CLRawMeteringPreferenceSnapshot(NSDictionary** outRawDict) {"),
            function_body(self.daemon, "static NSDictionary* CLRawBatteryMeteringReport(void) {"),
        ]

    def test_daemon_api_registered(self):
        self.assertIn('[api isEqualToString:@"get_raw_battery_metering"]', self.daemon)
        self.assertIn("CLRawBatteryMeteringReport()", self.daemon)

    def test_master_off_whitelist_includes_read_only_api(self):
        start = self.daemon.index("allowedAPIs = [NSSet setWithArray:@[")
        block = self.daemon[start:self.daemon.index("]];", start)]
        self.assertIn('@"get_raw_battery_metering"', block)

    def test_whitelist_fields_and_sources(self):
        body = function_body(self.daemon, "static NSDictionary* CLRawBatteryMeteringReport(void) {")
        self.assertIn('@"BatteryData"', body)
        self.assertIn('@"BatteryFCCData"', body)
        for field in ("DOD0", "Qmax", "ITMiscStatus", "Dod0AtQualifiedQmax", "ShutDownDOD0"):
            self.assertIn(f'@"{field}"', body)

    def test_missing_and_type_mismatch_semantics(self):
        body = function_body(self.daemon, "static NSDictionary* CLRawMeteringField(NSString* field, id rawValue) {")
        self.assertIn('@"missing"', body)
        self.assertIn('@"type_mismatch"', body)
        self.assertIn('@"expected_type"', body)
        self.assertIn('@"array"', body)

    def test_service_identity_recorded(self):
        body = function_body(self.daemon, "static NSDictionary* CLRawMeteringServiceSnapshot(io_service_t serv) {")
        self.assertIn("IOObjectGetClass", body)
        self.assertIn("IORegistryEntryGetName", body)
        self.assertIn("IORegistryEntryGetRegistryEntryID", body)

    def test_raw_and_preferences_are_separated(self):
        body = function_body(self.daemon, "static NSDictionary* CLRawBatteryMeteringReport(void) {")
        self.assertIn('report[@"raw_sources"]', body)
        self.assertIn('report[@"preferences"]', body)
        self.assertIn('report[@"comparison"]', body)
        self.assertIn('@"values_match"', body)
        prefs = function_body(self.daemon, "static NSDictionary* CLRawMeteringPreferenceSnapshot(NSDictionary** outRawDict) {")
        self.assertIn('@"preferences_disk"', prefs)
        self.assertIn('@"derived_not_raw"', prefs)
        self.assertIn('@"dod0_age_days"', prefs)

    def test_read_only_no_system_writes(self):
        forbidden = [
            "IORegistryEntrySetCFProperties",
            "CFPreferencesSet",
            "setObject:forKey",
            "writeToFile",
            "spawn(",
            "killall",
            "PowerUIAgent",
            "dictionaryWithContentsOfFile:path] write",
        ]
        for body in self._metering_functions():
            for token in forbidden:
                self.assertNotIn(token, body, f"raw metering must stay read-only: {token}")

    def test_no_silent_truncation(self):
        for body in self._metering_functions():
            self.assertNotIn("substringToIndex", body)
            self.assertNotIn("prefix(", body)

    def test_api_client_exposes_capture(self):
        self.assertIn("getRawBatteryMeteringWithCompletion", API_CLIENT_H.read_text())
        impl = API_CLIENT_M.read_text()
        self.assertIn('@"api": @"get_raw_battery_metering"', impl)

    def test_ui_entry_and_copy(self):
        body = function_body(self.adv, "- (void)setupContent {")
        self.assertIn('CLL(@"采集原始计量数据")', body)
        self.assertIn("CLAdvMCLRawMeteringRowTag", body)
        self.assertIn("captureRawMeteringTapped:", body)
        copy_body = function_body(self.adv, "- (void)copyMCLDiagnosticsTapped:(UITapGestureRecognizer *)tap {")
        self.assertIn('payload[@"last_raw_metering"]', copy_body)

    def test_bilingual_keys_present(self):
        keys = [
            '"采集原始计量数据"',
            '"采样失败：%@"',
            '"原始 DOD0：%@"',
            '"偏好 lastDOD0：%@"',
            '"不可用"',
            '"原始值与偏好不一致：偏好尚未接住新值。"',
            '"复制 JSON"',
        ]
        for path in (STRINGS_EN, STRINGS_ZH):
            text = path.read_text()
            for key in keys:
                self.assertIn(key, text)
