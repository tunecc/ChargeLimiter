from pathlib import Path
import os
import re
import tempfile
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


def strip_comments(source: str) -> str:
    """去掉块注释与行注释：断言只看代码，不被注释里的同名 token 误导。"""
    source = re.sub(r"/\*.*?\*/", "", source, flags=re.S)
    source = re.sub(r"//[^\n]*", "", source)
    return source


def clean_body(source: str, signature: str) -> str:
    return strip_comments(function_body(source, signature))


class MCLRawMeteringContractTests(unittest.TestCase):
    """mcl-raw-metering：只读原始计量采样（BatteryData/BatteryFCCData 白名单字段 + 服务身份 +
    PowerUI 偏好快照）。断言按数组字面量与字段路径锚定，避免因同名 token 出现在别处而恒真。"""

    @classmethod
    def setUpClass(cls):
        cls.daemon = DAEMON_MM.read_text()
        cls.adv = ADV_SETTINGS_M.read_text()

    def _report_body(self):
        return clean_body(self.daemon, "static NSDictionary* CLRawBatteryMeteringReport(void) {")

    def _metering_functions(self):
        return {
            "pref_path": clean_body(self.daemon, "static NSString* CLRawMeteringPrefPath(void) {"),
            "file_stat": clean_body(self.daemon, "static NSDictionary* CLRawMeteringFileStat(NSString* path) {"),
            "process": clean_body(self.daemon, "static NSDictionary* CLRawMeteringProcessSnapshot(const char* name) {"),
            "iso": clean_body(self.daemon, "static NSString* CLRawMeteringISOString(NSDate* date) {"),
            "encode": clean_body(self.daemon, "static NSDictionary* CLRawMeteringEncodeValue(id value) {"),
            "field": clean_body(self.daemon, "static NSDictionary* CLRawMeteringField(NSString* field, id rawValue) {"),
            "service": clean_body(self.daemon, "static NSDictionary* CLRawMeteringServiceSnapshot(io_service_t serv) {"),
            "prefs": clean_body(self.daemon, "static NSDictionary* CLRawMeteringPreferenceSnapshot(NSDictionary** outRawDict) {"),
            "report": self._report_body(),
        }

    def _api_branch(self):
        marker = '[api isEqualToString:@"get_raw_battery_metering"]'
        start = self.daemon.index(marker)
        return strip_comments(braced_block(self.daemon, start))

    def test_daemon_api_registered(self):
        self.assertIn('[api isEqualToString:@"get_raw_battery_metering"]', self.daemon)
        self.assertIn("CLRawBatteryMeteringReport()", self._api_branch())

    def test_master_off_whitelist_includes_read_only_api(self):
        start = self.daemon.index("allowedAPIs = [NSSet setWithArray:@[")
        block = self.daemon[start:self.daemon.index("]];", start)]
        self.assertIn('@"get_raw_battery_metering"', block)

    def test_whitelist_fields_and_sources_anchored_on_literals(self):
        body = self._report_body()
        self.assertIn(
            'NSArray* sourceNames = @[@"BatteryData", @"BatteryFCCData"];', body)
        self.assertIn(
            'NSArray* fieldNames = @[@"DOD0", @"Qmax", @"ITMiscStatus", @"Dod0AtQualifiedQmax", @"ShutDownDOD0"];',
            body)
        # 身份类字段不得进入白名单
        self.assertNotIn('@"Serial"', body)

    def test_missing_and_type_mismatch_semantics(self):
        body = clean_body(self.daemon, "static NSDictionary* CLRawMeteringField(NSString* field, id rawValue) {")
        self.assertIn('@{ @"status": @"missing" }', body)
        self.assertIn('out[@"status"] = @"type_mismatch";', body)
        self.assertIn('out[@"expected_type"] = @"array";', body)

    def test_service_identity_recorded(self):
        body = self._metering_functions()["service"]
        self.assertIn("IOObjectGetClass", body)
        self.assertIn("IORegistryEntryGetName", body)
        self.assertIn("IORegistryEntryGetRegistryEntryID", body)
        for key in ("class", "name", "entry_id"):
            self.assertIn(f'info[@"{key}"]', body)

    def test_error_statuses_explicit(self):
        body = self._report_body()
        self.assertIn('report[@"status"] = @"service_unavailable";', body)
        self.assertIn('report[@"status"] = @"read_failed";', body)
        self.assertIn('report[@"read_rc"] = @(kr);', body)
        self.assertIn('report[@"matched_service"]', body)

    def test_raw_and_preferences_are_separated(self):
        body = self._report_body()
        self.assertIn('report[@"raw_sources"]', body)
        self.assertIn('report[@"preferences"]', body)
        self.assertIn('report[@"comparison"]', body)
        self.assertIn('comparison[@"values_match"]', body)
        prefs = self._metering_functions()["prefs"]
        self.assertIn('@"preferences_disk"', prefs)
        self.assertIn('@"derived_not_raw"', prefs)
        self.assertIn('@"lastDOD0Update"', prefs)

    def test_read_order_and_time_boundaries(self):
        body = self._report_body()
        self.assertIn(
            'report[@"read_order"] = @[@"proof_before", @"service", @"raw_properties", '
            '@"preferences", @"comparison", @"proof_after"];', body)
        self.assertIn('report[@"started_at"]', body)
        self.assertIn('report[@"started_at_iso"]', body)
        self.assertIn('report[@"finished_at"]', body)
        self.assertIn('report[@"finished_at_iso"]', body)
        self.assertIn('report[@"duration_ms"]', body)

    def test_schema_and_read_only_flags(self):
        body = self._report_body()
        self.assertIn('report[@"schema"] = @"comet.raw-metering.v1";', body)
        self.assertIn('report[@"read_only"] = @YES;', body)

    def test_readonly_proof_before_after_and_computed(self):
        body = self._report_body()
        # 前后各一次独立读取，不得复用 before 快照
        self.assertIn("NSDictionary* prefStatBefore = CLRawMeteringFileStat(CLRawMeteringPrefPath());", body)
        self.assertIn("NSDictionary* prefStatAfter = CLRawMeteringFileStat(CLRawMeteringPrefPath());", body)
        self.assertIn('NSDictionary* powerUIBefore = CLRawMeteringProcessSnapshot("PowerUIAgent");', body)
        self.assertIn('NSDictionary* powerUIAfter = CLRawMeteringProcessSnapshot("PowerUIAgent");', body)
        self.assertNotIn("prefStatAfter = prefStatBefore", body)
        self.assertNotIn("powerUIAfter = powerUIBefore", body)
        # 只有前后都成功观测才给 unchanged；失败必须是 null + unavailable
        self.assertIn('BOOL prefObserved = [prefStatBefore[@"status"] isEqualToString:@"ok"]', body)
        self.assertIn('&& [prefStatAfter[@"status"] isEqualToString:@"ok"];', body)
        self.assertIn('BOOL procObserved = [powerUIBefore[@"status"] isEqualToString:@"ok"]', body)
        self.assertIn('&& [powerUIAfter[@"status"] isEqualToString:@"ok"];', body)
        self.assertIn("id prefUnchanged = [NSNull null];", body)
        self.assertIn("if (prefObserved) {", body)
        self.assertIn("id procUnchanged = [NSNull null];", body)
        self.assertIn("if (procObserved) {", body)
        self.assertIn('[prefStatBefore[@"mtime_epoch"] isEqual:prefStatAfter[@"mtime_epoch"]]', body)
        self.assertIn('[prefStatBefore[@"size"] isEqual:prefStatAfter[@"size"]]', body)
        normalize = lambda text: re.sub(r"\s+", " ", text).strip()
        self.assertIn(
            normalize('prefUnchanged = @([prefStatBefore[@"mtime_epoch"] isEqual:prefStatAfter[@"mtime_epoch"]] '
                      '&& [prefStatBefore[@"size"] isEqual:prefStatAfter[@"size"]]);'),
            normalize(body))
        self.assertNotIn('|| [prefStatBefore[@"size"]', body)
        self.assertIn("@([powerUIBefore isEqual:powerUIAfter])", body)
        self.assertIn('@"unchanged": prefUnchanged', body)
        self.assertIn('@"unchanged": procUnchanged', body)
        self.assertIn('@"verification": prefObserved ? @"confirmed" : @"unavailable"', body)
        self.assertIn('@"verification": procObserved ? @"confirmed" : @"unavailable"', body)
        self.assertIn('@"note": @"same_capture_before_after"', body)

    def test_matched_service_uses_detected_value(self):
        body = self._report_body()
        self.assertIn('report[@"matched_service"] = matched;', body)
        self.assertNotIn('report[@"matched_service"] = @"AppleSmartBattery";', body)
        # AppleSmartBattery 必须优先于 IOPMPowerSource 探测
        apple_at = body.index('IOServiceMatching("AppleSmartBattery")')
        power_at = body.index('IOServiceMatching("IOPMPowerSource")')
        self.assertLess(apple_at, power_at)
        self.assertIn('matched = @"AppleSmartBattery";', body[:power_at])
        # 两支必须各自写入与探测结果一致的身份（fallback 不得写成 Apple）
        self.assertIn('matched = @"IOPMPowerSource";', body)
        # 用正则统计赋值，等价拼写（括号/copy/变量中转）同样会被抓到
        body_wo_decl = body.replace("NSString* matched = nil;", "")
        self.assertEqual(len(re.findall(r"\bmatched\s*=", body_wo_decl)), 2)
        apple_guard = body.index("if (serv != IO_OBJECT_NULL) {")
        self.assertIn('matched = @"AppleSmartBattery";', braced_block(body, apple_guard))
        fallback_guard = body.index("if (serv != IO_OBJECT_NULL) {", power_at)
        self.assertIn('matched = @"IOPMPowerSource";', braced_block(body, fallback_guard))
        # 报告只允许两处赋值：unavailable 的 NSNull 与 matched 变量
        self.assertEqual(body.count('report[@"matched_service"] ='), 2)

    def test_values_match_block_exact(self):
        body = self._report_body()
        block = (
            'if (rawDod0 != nil && [prefDod0 isKindOfClass:[NSArray class]] && [prefDod0 count] > 0) { '
            'comparison[@"values_match"] = @([(NSArray*)rawDod0 isEqualToArray:(NSArray*)prefDod0]); '
            '} else { comparison[@"values_match"] = [NSNull null]; }'
        )
        normalize = lambda text: re.sub(r"\s+", " ", text).strip()
        self.assertIn(normalize(block), normalize(body))
        for constant in ("@YES", "@NO", "@(1)", "@(0)"):
            self.assertNotIn(f'comparison[@"values_match"] = {constant};', body)

    def test_readonly_snapshots_use_read_only_apis(self):
        funcs = self._metering_functions()
        self.assertIn("stat(", funcs["file_stat"])
        self.assertNotIn("open(", funcs["file_stat"])
        self.assertIn("sysctl(mib, 3, nullptr, &length, nullptr, 0)", funcs["process"])
        self.assertIn("sysctl(mib, 3, list, &length, nullptr, 0)", funcs["process"])
        for forbidden in ("kill(", "signal(", "spawn(", "IORegistryEntrySetCFProperty"):
            self.assertNotIn(forbidden, funcs["process"])
            self.assertNotIn(forbidden, funcs["file_stat"])

    def test_service_identity_success_branches(self):
        body = self._metering_functions()["service"]
        class_block = braced_block(body, body.index("if (IOObjectGetClass"))
        self.assertIn('info[@"class"]', class_block)
        name_block = braced_block(body, body.index("if (IORegistryEntryGetName"))
        self.assertIn('info[@"name"]', name_block)
        id_block = braced_block(body, body.index("if (IORegistryEntryGetRegistryEntryID"))
        self.assertIn('info[@"entry_id"] = @(entryID);', id_block)

    def test_matched_service_in_both_paths(self):
        body = self._report_body()
        self.assertGreaterEqual(body.count('report[@"matched_service"]'), 2)

    def test_source_level_type_mismatch(self):
        body = self._report_body()
        self.assertIn('sourceOut[@"status"] = @"type_mismatch";', body)
        self.assertIn('sourceOut[@"actual_type"] = NSStringFromClass([rawSource class])', body)

    def test_values_match_expression_exact(self):
        body = self._report_body()
        self.assertIn(
            'comparison[@"values_match"] = @([(NSArray*)rawDod0 isEqualToArray:(NSArray*)prefDod0]);',
            body)
        # 只允许「整组比较」与「null 分支」两处赋值；出现第三处（如死语句 + 恒真）即失败
        self.assertEqual(body.count('comparison[@"values_match"] ='), 2)
        self.assertNotIn('comparison[@"values_match"] = @YES;', body)
        self.assertNotIn('comparison[@"values_match"] = @NO;', body)

    def test_type_guard_before_subscripting_sources(self):
        body = self._report_body()
        self.assertIn(
            'batteryData = [properties[@"BatteryData"] isKindOfClass:[NSDictionary class]]', body)
        self.assertIn(
            'batteryFCCData = [properties[@"BatteryFCCData"] isKindOfClass:[NSDictionary class]]', body)
        self.assertNotIn('properties[@"BatteryData"][@"DOD0"]', body)
        self.assertNotIn('properties[@"BatteryFCCData"][@"DOD0"]', body)

    def test_values_match_compares_whole_array(self):
        body = self._report_body()
        self.assertIn("isEqualToArray", body)
        self.assertNotIn("rawDod0[0]", body)

    def test_bool_detected_by_cftype(self):
        body = self._metering_functions()["encode"]
        self.assertIn("CFBooleanGetTypeID", body)
        self.assertNotIn("@encode(BOOL)", body)

    def test_read_only_no_system_writes(self):
        forbidden = [
            "IORegistryEntrySetCFProperty",  # 同时覆盖单数与复数
            "CFPreferencesSet",
            "setObject:forKey",
            "writeToFile",
            "spawn(",
            "kill(",
            "killall",
            "signal(",
            "pkill",
            "launchctl",
            "NSUserDefaults",
            "exit(",
        ]
        bodies = dict(self._metering_functions())
        bodies["api_branch"] = self._api_branch()
        for name, body in bodies.items():
            for token in forbidden:
                self.assertNotIn(token, body, f"raw metering[{name}] must stay read-only: {token}")

    def test_no_silent_truncation(self):
        for body in self._metering_functions().values():
            self.assertNotIn("substringToIndex", body)
            self.assertNotIn("prefix(", body)

    def test_api_client_exposes_capture_and_mock(self):
        self.assertIn("getRawBatteryMeteringWithCompletion", API_CLIENT_H.read_text())
        impl = API_CLIENT_M.read_text()
        self.assertIn('@"api": @"get_raw_battery_metering"', impl)
        mock = clean_body(impl, "- (NSDictionary *)mockResponseForAPI:(NSString *)api params:(NSDictionary *)params {")
        self.assertIn('@"get_raw_battery_metering"', mock)
        self.assertIn("comet.raw-metering.v1", mock)

    def test_ui_entry_copy_and_previous_capture(self):
        body = clean_body(self.adv, "- (void)setupContent {")
        self.assertIn('CLL(@"采集原始计量数据")', body)
        self.assertIn("CLAdvMCLRawMeteringRowTag", body)
        self.assertIn("captureRawMeteringTapped:", body)

        run_body = clean_body(self.adv, "- (void)runRawMeteringCapture {")
        self.assertIn('annotated[@"previous_capture"]', run_body)
        self.assertIn('@"raw_dod0_changed"', run_body)
        self.assertIn("BOOL currentAvailable = (currentDOD0 != nil && currentDOD0 != (id)[NSNull null]);", run_body)
        # 比较分支与保存分支各有一处守卫，两处都必须保留
        self.assertEqual(run_body.count("if (currentAvailable) {"), 2)
        first_guard = run_body.index("if (currentAvailable) {")
        self.assertIn('@"raw_dod0_changed"', braced_block(run_body, first_guard))
        second_guard = run_body.index("if (currentAvailable) {", first_guard + 1)
        self.assertIn("self.lastRawMeteringDOD0 = currentDOD0;", braced_block(run_body, second_guard))
        self.assertIn('@"raw_dod0_changed": [NSNull null]', run_body)
        self.assertIn('@"reason": @"current_unavailable"', run_body)
        self.assertIn("if (currentAvailable) {", run_body)
        self.assertIn("setRawMeteringRowEnabled:NO", run_body)
        self.assertIn("copyRawMeteringJSON", run_body)

        disable_body = clean_body(self.adv, "- (void)setRawMeteringRowEnabled:(BOOL)enabled {")
        self.assertIn("row.userInteractionEnabled = enabled", disable_body)
        self.assertIn("row.alpha = enabled ? 1.0 : 0.5", disable_body)

        copy_body = clean_body(self.adv, "- (void)copyMCLDiagnosticsTapped:(UITapGestureRecognizer *)tap {")
        self.assertIn('payload[@"last_raw_metering"]', copy_body)

        summary = clean_body(self.adv, "- (NSString *)rawMeteringSummaryMessage:(NSDictionary *)result {")
        self.assertIn('result[@"readonly_proof"]', summary)
        self.assertIn('id prefFlag = proof[@"preferences"][@"unchanged"];', summary)
        self.assertIn('id procFlag = proof[@"powerui_agent"][@"unchanged"];', summary)
        self.assertIn("[prefFlag isKindOfClass:[NSNumber class]]", summary)
        self.assertIn("[procFlag isKindOfClass:[NSNumber class]]", summary)
        self.assertIn("(prefSame && processSame)", summary)
        self.assertIn("BOOL prefSame = [prefFlag boolValue];", summary)
        self.assertIn("BOOL processSame = [procFlag boolValue];", summary)
        self.assertNotIn("BOOL prefSame = YES;", summary)
        self.assertNotIn("BOOL processSame = YES;", summary)
        # 两个「不可用」分支必须是真实的 else if 条件，不能改成 else if (NO)
        self.assertIn("} else if (previous != nil) {", summary)
        self.assertIn("} else if (proof != nil) {", summary)
        self.assertNotIn("else if (NO)", summary)
        self.assertIn("只读自证：偏好与进程均未变化", summary)
        self.assertIn("只读自证：采样不可用（部分快照失败）", summary)
        self.assertIn('id changedFlag = previous[@"raw_dod0_changed"];', summary)
        self.assertIn("[changedFlag isKindOfClass:[NSNumber class]]", summary)
        self.assertIn("本次原始 DOD0 不可用，未进行变化比较。", summary)

    def test_bilingual_keys_present(self):
        keys = [
            '"采集原始计量数据"',
            '"采样失败：%@"',
            '"原始 DOD0：%@"',
            '"偏好 lastDOD0：%@"',
            '"不可用"',
            '"原始值与偏好不一致：偏好尚未接住新值。"',
            '"复制 JSON"',
            '"只读自证：偏好与进程均未变化"',
            '"只读自证：采样不可用（部分快照失败）"',
            '"本次原始 DOD0 不可用，未进行变化比较。"',
        ]
        for path in (STRINGS_EN, STRINGS_ZH):
            text = path.read_text()
            for key in keys:
                self.assertIn(key, text)


class MCLLearningFieldsContractTests(unittest.TestCase):
    """mcl-metering-learning：扩展只读采样以覆盖计量学习状态字段组。"""

    @classmethod
    def setUpClass(cls):
        cls.daemon = DAEMON_MM.read_text()
        cls.adv = ADV_SETTINGS_M.read_text()

    def _report_body(self):
        return strip_comments(function_body(
            self.daemon, "static NSDictionary* CLRawBatteryMeteringReport(void) {"))

    def test_learning_group_defined(self):
        body = self._report_body()
        for group in ("ocv", "qmax", "ra", "dod", "status"):
            self.assertIn(f'@"group": @"{group}"', body)
        self.assertIn('report[@"learning"]', body)

    def test_learning_fields_whitelisted(self):
        body = self._report_body()
        for field in ("OCV", "OCVData", "TimeSinceLastOCV", "LTOCVRestCounter",
                      "LTOCVRestCounterHsp", "QmaxUpdateDisqualified",
                      "QmaxDisqualificationReason", "QmaxUpdSuccessCount", "QmaxUpdFailCount",
                      "RaUpdateDisqualified", "ResistanceUpdatedDisabledCount",
                      "PresentDOD", "DODatEOC", "ShutDownPresentDOD",
                      "StatusFlags", "DriverStatusBits", "OperationStatus"):
            self.assertIn(f'@"{field}"', body, field)

    def test_source_path_recorded(self):
        body = self._report_body()
        self.assertIn('entry[@"source_path"]', body)
        # 三处探测来源都必须存在（根属性最优先），且缺失的键必须安全降级
        self.assertIn('@{ @"path": @"(root)", @"dict": properties }', body)
        self.assertIn('@{ @"path": @"BatteryData", @"dict": properties[@"BatteryData"] ?: @{} }', body)
        self.assertIn('@{ @"path": @"BatteryFCCData", @"dict": properties[@"BatteryFCCData"] ?: @{} }', body)
        root_at = body.index('@"path": @"(root)"')
        bd_at = body.index('@"path": @"BatteryData"')
        fcc_at = body.index('@"path": @"BatteryFCCData"')
        self.assertLess(root_at, bd_at)
        self.assertLess(bd_at, fcc_at)

    def test_multi_source_and_status(self):
        body = self._report_body()
        self.assertIn('fieldOut[scope[@"path"]] = entry;', body)
        self.assertIn('@"multi_source"', body)
        self.assertIn('fieldOut[@"found_in"]', body)
        # found_in 必须先用命中数算好、最后才写 status（否则 allKeys 会把 status 算进去）
        found_at = body.index('fieldOut[@"found_in"] = foundIn;')
        status_at = body.index('fieldOut[@"status"] = status;')
        self.assertLess(found_at, status_at)
        self.assertIn('NSUInteger hits = fieldOut.count;', body)
        self.assertIn('fieldOut[scope[@"path"]] = entry;', body)
        self.assertNotIn('hits = fieldOut.count + 1', body)
        loop_start = body.index('for (NSDictionary* scope in learningScopes) {')
        loop_end = body.index('if (malformed.count > 0)')
        self.assertNotIn('break;', body[loop_start:loop_end])

    def test_malformed_source_reports_read_failed(self):
        body = self._report_body()
        self.assertIn("if (container == nil) {", body)
        self.assertIn('if (![container isKindOfClass:[NSDictionary class]]) {', body)
        self.assertIn('fieldOut[@"read_failed_sources"] = malformed;', body)
        # malformed 必须真的被 append，否则声明了却不记录
        self.assertIn("[malformed addObject:", body)
        # 容器为 nil 只能是「没有该来源」，不能当读取失败
        nil_branch = body[body.index("if (container == nil) {"):
                        body.index('if (![container isKindOfClass:[NSDictionary class]]) {')]
        self.assertNotIn("malformed", nil_branch)

    def test_missing_reports_searched_scopes(self):
        body = self._report_body()
        self.assertIn('@"searched"', body)
        self.assertIn('NSString* status = hits == 0 ? @"missing"', body)
        self.assertIn('fieldOut[@"searched"] = @[@"(root)", @"BatteryData", @"BatteryFCCData"];', body)

    def test_learning_is_read_only(self):
        body = self._report_body()
        start = body.index('NSArray* learningGroups')
        end = body.index('report[@"learning"] = learning;')
        block = body[start:end]
        for forbidden in ("SetCFProperty", "CFPreferencesSet", "writeToFile", "spawn(",
                          "kill(", "killall", "GasGaugeUpdate", "BatteryAuth",
                          "IORegistryEntrySet", "restore"):
            self.assertNotIn(forbidden, block, forbidden)

    def test_ui_shows_learning_summary(self):
        summary = strip_comments(function_body(
            self.adv, "- (NSString *)rawMeteringSummaryMessage:(NSDictionary *)result {"))
        self.assertIn("rawMeteringLearningSummary:", summary)
        learn = strip_comments(function_body(
            self.adv, "- (NSString *)rawMeteringLearningSummary:(NSDictionary *)learning {"))
        self.assertIn('@"ocv"', learn)
        self.assertIn('@"qmax"', learn)
        self.assertIn('@"TimeSinceLastOCV"', learn)
        self.assertIn('@"QmaxUpdateDisqualified"', learn)
        self.assertIn('@"RaUpdateDisqualified"', learn)
        self.assertIn('@"StatusFlags"', learn)
        self.assertIn("计量学习状态：", learn)

    def test_bilingual_learning_header(self):
        for path in (STRINGS_EN, STRINGS_ZH):
            self.assertIn('"计量学习状态："', path.read_text())



# 运行期 harness 模板：@LEARNING_BLOCK@ 会被替换成 daemon.mm 里的真实 learning 代码。
HARNESS_TEMPLATE = r"""
#import <Foundation/Foundation.h>

static NSDictionary *CLRawMeteringField(NSString *field, id rawValue) {
    if (rawValue == nil) {
        return @{ @"status": @"missing" };
    }
    if ([field isEqualToString:@"DOD0"] && ![rawValue isKindOfClass:[NSArray class]]) {
        return @{ @"status": @"type_mismatch", @"expected_type": @"array" };
    }
    return @{ @"status": @"ok", @"value": rawValue };
}

// 语义断言：hits 必须是真实命中的来源数。
// 若 hits 被改成 fieldOut.count +/- n，单来源字段会变成 multi_source、
// 缺失字段会变成 ok，found_in 也会从字符串退化成数组。
static int expectField(NSDictionary *learning, NSString *group, NSString *field,
                       NSString *wantStatus, id wantFoundIn) {
    NSDictionary *e = learning[group][field];
    if (![e isKindOfClass:[NSDictionary class]]) {
        fprintf(stderr, "field %s absent from learning\n", [field UTF8String]);
        return 12;
    }
    NSString *gotStatus = e[@"status"];
    if (![gotStatus isEqualToString:wantStatus]) {
        fprintf(stderr, "%s status=%s want=%s\n", [field UTF8String],
                [gotStatus UTF8String], [wantStatus UTF8String]);
        return 13;
    }
    id gotFoundIn = e[@"found_in"];
    if ([wantFoundIn isKindOfClass:[NSNull class]]) {
        if (gotFoundIn != nil && ![gotFoundIn isKindOfClass:[NSNull class]]) {
            fprintf(stderr, "%s found_in=%s want=null\n",
                    [field UTF8String], [[gotFoundIn description] UTF8String]);
            return 14;
        }
        return 0;
    }
    if ([wantFoundIn isKindOfClass:[NSString class]]) {
        if (![gotFoundIn isKindOfClass:[NSString class]] || ![gotFoundIn isEqual:wantFoundIn]) {
            fprintf(stderr, "%s found_in=%s want=%s\n", [field UTF8String],
                    [[gotFoundIn description] UTF8String], [wantFoundIn UTF8String]);
            return 15;
        }
        return 0;
    }
    if (![gotFoundIn isKindOfClass:[NSArray class]]) {
        fprintf(stderr, "%s found_in=%s want=array\n",
                [field UTF8String], [[gotFoundIn description] UTF8String]);
        return 16;
    }
    NSSet *got = [NSSet setWithArray:gotFoundIn];
    NSSet *want = [NSSet setWithArray:wantFoundIn];
    if (got.count != [wantFoundIn count] || ![got isEqualToSet:want]) {
        fprintf(stderr, "%s found_in=%s want=%s\n", [field UTF8String],
                [[gotFoundIn description] UTF8String], [[wantFoundIn description] UTF8String]);
        return 17;
    }
    return 0;
}

int main(void) {
    @autoreleasepool {
        BOOL missingKey = [[[NSProcessInfo processInfo] environment][@"MISSING_KEY"] isEqualToString:@"1"];
        NSMutableDictionary *properties = [NSMutableDictionary dictionary];
        properties[@"BatteryData"] = @{ @"DOD0": @[@9338], @"PresentDOD": @[@60], @"OCV": @[@4000] };
        if (!missingKey) {
            properties[@"BatteryFCCData"] = @{ @"DOD0": @[@9338], @"OCV": @[@4000] };
        }
        @LEARNING_BLOCK@
        if (![learning isKindOfClass:[NSDictionary class]]) {
            fprintf(stderr, "learning missing\n");
            return 9;
        }
        // found_in 不得包含元数据键
        for (NSString *group in learning) {
            for (NSString *field in learning[group]) {
                NSDictionary *e = learning[group][field];
                id fi = e[@"found_in"];
                if ([fi isKindOfClass:[NSString class]]) {
                    if ([fi isEqualToString:@"status"] || [fi isEqualToString:@"found_in"]) {
                        fprintf(stderr, "found_in polluted: %s\n", [field UTF8String]);
                        return 10;
                    }
                }
                if ([fi isKindOfClass:[NSArray class]]) {
                    for (NSString *p in fi) {
                        if ([p isEqualToString:@"status"] || [p isEqualToString:@"found_in"]) {
                            fprintf(stderr, "found_in polluted: %s\n", [field UTF8String]);
                            return 11;
                        }
                    }
                }
            }
        }
        // hits 语义：单来源/双来源/零来源的 status 与 found_in 必须准确
        int rc = expectField(learning, @"dod", @"PresentDOD", @"ok", @"BatteryData");
        if (rc == 0) rc = expectField(learning, @"ocv", @"OCV",
                                      missingKey ? @"ok" : @"multi_source",
                                      missingKey ? (id)@"BatteryData"
                                                 : (id)@[@"BatteryData", @"BatteryFCCData"]);
        if (rc == 0) rc = expectField(learning, @"dod", @"DODatEOC", @"missing", [NSNull null]);
        if (rc == 0) {
            // missing 字段必须带 searched 探测来源
            NSArray *searched = learning[@"dod"][@"DODatEOC"][@"searched"];
            if (![searched isKindOfClass:[NSArray class]] || searched.count != 3) {
                fprintf(stderr, "searched missing or wrong count\n");
                rc = 18;
            }
        }
        if (rc != 0) {
            return rc;
        }
        fprintf(stdout, "ok groups=%lu\n", (unsigned long)learning.count);
    }
    return 0;
}
"""

class MCLLearningRuntimeTests(unittest.TestCase):
    """运行期验证：用 Objective-C 编译同段逻辑实跑，防止文本合约漏掉 nil 插入崩溃。

    Verifier 指出：旧 learningScopes 在字典字面量里直接取缺失的 BatteryFCCData，
    会在目标设备（iPhone16,2/21B80 无该键）必现 NSInvalidArgumentException，
    而 32 项文本合约当时全绿。这里用真实 ObjC 运行期复现同一路径。
    """

    HARNESS = ROOT / "tests" / "harness_mcl_learning.mm"

    def _extract_learning_block(self) -> str:
        """从 daemon.mm 机械提取 learning 生产代码，而不是用复刻版。

        Verifier 指出：复刻 harness 在 daemon 已坏时仍可能全绿，
        因此这里直接拼接源文件里的原文，确保测的就是线上代码。
        """
        src = DAEMON_MM.read_text()
        start = src.index("NSArray* learningGroups = @[")
        end = src.index('report[@"learning"] = learning;')
        return src[start:end]

    def _compile_and_run(self, missing_key: bool) -> int:
        import subprocess as sp
        sdk = ("/Applications/Xcode.app/Contents/Developer/Platforms/MacOSX.platform"
               "/Developer/SDKs/MacOSX.sdk")
        if not Path(sdk).exists():
            self.skipTest("macOS SDK unavailable")
        learning_block = self._extract_learning_block()
        main_src = HARNESS_TEMPLATE.replace("@LEARNING_BLOCK@", learning_block)
        work = Path(tempfile.mkdtemp())
        src = work / "harness.mm"
        src.write_text(main_src)
        binary = work / "harness"
        cc = ["clang", "-x", "objective-c", "-framework", "Foundation",
              "-isysroot", sdk, "-o", str(binary), str(src)]
        r = sp.run(cc, capture_output=True, text=True)
        if r.returncode != 0:
            self.fail(f"harness compile failed: {r.stderr[:400]}")
        env = dict(os.environ, MISSING_KEY="1" if missing_key else "0")
        return sp.run([str(binary)], capture_output=True, text=True, env=env).returncode

    def test_missing_subdictionary_does_not_crash(self):
        rc = self._compile_and_run(missing_key=True)
        self.assertEqual(rc, 0, "missing sub-dictionary must not crash")

    def test_all_present_still_works(self):
        rc = self._compile_and_run(missing_key=False)
        self.assertEqual(rc, 0)


class MCLLearningUIContractTests(unittest.TestCase):
    """A3：UI 必须显示来源、分组与可翻译状态标签。"""

    @classmethod
    def setUpClass(cls):
        cls.adv = ADV_SETTINGS_M.read_text()

    def test_ui_reads_source_path(self):
        summary = strip_comments(function_body(
            self.adv, "- (NSString *)rawMeteringLearningSummary:(NSDictionary *)learning {"))
        entry_text = strip_comments(function_body(
            self.adv, "- (NSString *)rawMeteringLearningEntryText:(NSDictionary *)entry {"))
        self.assertIn('source_path', entry_text)
        self.assertIn('rawMeteringLearningEntryText:', summary)

    def test_ui_shows_groups(self):
        summary = strip_comments(function_body(
            self.adv, "- (NSString *)rawMeteringLearningSummary:(NSDictionary *)learning {"))
        for group in ("ocv", "qmax", "ra", "dod", "status"):
            self.assertIn(f'@"{group}"', summary)
        self.assertIn('groupTitles[group]', summary)
        self.assertNotIn('@"ocv" == group', summary)

    def test_ui_translates_status(self):
        entry_text = strip_comments(function_body(
            self.adv, "- (NSString *)rawMeteringLearningEntryText:(NSDictionary *)entry {"))
        self.assertIn('CLL(@"未采集到")', entry_text)
        self.assertIn('CLL(@"多来源")', entry_text)
        self.assertIn('CLL(@"部分来源读取失败")', entry_text)
        # 状态标签整串来自 CLL，不允许出现裸字面量兜底
        self.assertNotIn('entry[@"status"] ?:', entry_text)
        self.assertNotIn('@"unknown"', entry_text)
        # 任何分支都不得把原始 status 字符串直接返回给用户
        self.assertNotIn("return status;", entry_text)

    def test_bilingual_group_keys(self):
        for path in (STRINGS_EN, STRINGS_ZH):
            text = path.read_text()
            for key in ('"OCV 组"', '"QMax 合格组"', '"状态位组"', '"未采集到"',
                        '"多来源"', '"部分来源读取失败"'):
                self.assertIn(key, text)


class MCLSMCContractTests(unittest.TestCase):
    """mcl-smc-gauge-probe：SMC 只读探针文本合约。

    静态取证结论（brief Decisions）：iOS 17.1 AppleSMC SMCC 外部方法表只有 3 项
    （0=open / 1=close / 2=读键，StructIStructO 可变长），无 write-key、无键枚举
    selector。合约锁住：只读 selector 集合、双字节序尝试、失败结构化语义、值截断。
    """

    @classmethod
    def setUpClass(cls):
        cls.daemon = DAEMON_MM.read_text()
        cls.probe_body = clean_body(
            cls.daemon, "static NSDictionary* CLSMCProbe(void) {")
        cls.read_key_body = clean_body(
            cls.daemon, "static kern_return_t CLSMCReadKey(io_connect_t connect, const char keyBytes[4],\n                                  CLSMCParamStruct* outParams) {")

    def test_read_key_uses_only_read_selector(self):
        # 唯一的结构体调用必须是 selector 2（读键）；不得出现写路径
        self.assertIn("kCLSMCSelectReadKey", self.read_key_body)
        self.assertNotIn("WriteKey", self.daemon)
        # 结构体调用只允许存在于 CLSMCReadKey 内（probe 体内出现即意味着绕过只读封装）
        self.assertNotIn("IOConnectCallStructMethod", self.probe_body)

    def test_open_and_close_paths_present(self):
        self.assertIn("kCLSMCSelectOpen", self.probe_body)
        self.assertIn("kCLSMCSelectClose", self.probe_body)
        self.assertIn("IOServiceClose(", self.probe_body)
        self.assertIn("IOObjectRelease(", self.probe_body)

    def test_dual_byte_order_attempt(self):
        # 每键两种 4 字节序都要尝试；字节序结论不得写死
        self.assertIn("for (NSUInteger order = 0; order < 2 && status == nil; order++)",
                      self.probe_body)
        self.assertIn('order == 0 ? @"displayed" : @"reversed"', self.probe_body)
        self.assertIn('byte_order_hit"] = orderHit ?: [NSNull null]', self.probe_body)

    def test_failure_semantics_structured(self):
        # 服务缺失 / open 被拒 / 全调用失败都必须 available=NO + reason，不得抛异常
        self.assertIn('failure = @"service_not_found";', self.probe_body)
        self.assertIn('io_service_open_failed_0x', self.probe_body)
        self.assertIn('@"no_structured_response"', self.probe_body)
        self.assertIn('out[@"available"] = @NO;', self.probe_body)
        self.assertIn('out[@"available"] = @YES;', self.probe_body)
        self.assertNotIn("@throw", self.probe_body)

    def test_value_cap_and_truncation_flag(self):
        # data 上限 32 字节；截断必须显式标注
        self.assertIn("row[@\"value_truncated\"] = @(n > 32);", self.probe_body)
        self.assertIn("if (n > 32) {", self.probe_body)
        self.assertIn("n = 32;", self.probe_body)

    def test_known_key_hints_annotated(self):
        hints = clean_body(
            self.daemon, "static NSDictionary<NSString*, NSString*>* CLSMCKeyHints(void) {")
        self.assertIn('@"1DQB": @"chip_dod0"', hints)
        self.assertIn('@"2DQB": @"dod0_at_qualified_qmax"', hints)
        self.assertIn('@"u0QI": @"present_dod"', hints)

    def test_param_struct_layout_locked(self):
        self.assertIn("static_assert(sizeof(CLSMCParamStruct) == 88", self.daemon)

    def test_report_carries_smc_section(self):
        self.assertIn('report[@"smc"] = CLSMCProbe();', self.daemon)


class MCLSMCRuntimeTests(unittest.TestCase):
    """运行期验证：从 daemon.mm 机械提取 SMC 探针原文，在 macOS 上编译实跑。

    macOS 同样有 AppleSMC 服务且 0/1/2 selector 语义一致——本测试会真实发起只读
    SMC 访问；无论通道可用与否，探针都必须返回结构化结果且不崩溃。
    """

    PROBE_START = 'extern "C" kern_return_t IOServiceOpen'
    PROBE_END = "static NSDictionary* CLRawBatteryMeteringReport(void) {"

    def _extract_probe_block(self) -> str:
        src = DAEMON_MM.read_text()
        start = src.index(self.PROBE_START)
        end = src.index(self.PROBE_END)
        return src[start:end]

    def _compile_and_run(self) -> int:
        import subprocess as sp
        sdk = ("/Applications/Xcode.app/Contents/Developer/Platforms/MacOSX.platform"
               "/Developer/SDKs/MacOSX.sdk")
        if not Path(sdk).exists():
            self.skipTest("macOS SDK unavailable")
        probe_block = self._extract_probe_block()
        main_src = r"""
#import <Foundation/Foundation.h>
#import <IOKit/IOKitLib.h>

@PROBE_BLOCK@

int main(void) {
    @autoreleasepool {
        NSDictionary *smc = CLSMCProbe();
        if (![smc isKindOfClass:[NSDictionary class]]) {
            fprintf(stderr, "smc probe returned non-dict\n");
            return 9;
        }
        NSNumber *available = smc[@"available"];
        if (![available isKindOfClass:[NSNumber class]]) {
            fprintf(stderr, "available must be NSNumber\n");
            return 10;
        }
        NSArray *rows = smc[@"table_keys"];
        if (![rows isKindOfClass:[NSArray class]]) {
            fprintf(stderr, "table_keys must be NSArray\n");
            return 11;
        }
        for (NSDictionary *row in rows) {
            if (![row isKindOfClass:[NSDictionary class]]) {
                return 12;
            }
            if (![row[@"key"] isKindOfClass:[NSString class]] ||
                ![row[@"status"] isKindOfClass:[NSString class]]) {
                return 13;
            }
            id hit = row[@"byte_order_hit"];
            if (hit != nil && hit != [NSNull null] && ![hit isKindOfClass:[NSString class]]) {
                return 14;
            }
            if ([row[@"status"] isEqualToString:@"ok"]) {
                if (![row[@"value_hex"] isKindOfClass:[NSString class]] ||
                    ![row[@"type"] isKindOfClass:[NSString class]] ||
                    ![row[@"size"] isKindOfClass:[NSNumber class]]) {
                    return 15;
                }
            }
        }
        if ([available boolValue]) {
            if (![smc[@"key_hits"] isKindOfClass:[NSNumber class]] ||
                ![smc[@"key_count_attempted"] isKindOfClass:[NSNumber class]]) {
                return 16;
            }
            if (rows.count != [smc[@"key_count_attempted"] unsignedIntegerValue]) {
                fprintf(stderr, "rows != key_count_attempted\n");
                return 17;
            }
        } else {
            if (![smc[@"reason"] isKindOfClass:[NSString class]]) {
                fprintf(stderr, "unavailable probe must carry reason\n");
                return 18;
            }
        }
        fprintf(stdout, "ok available=%d rows=%lu\n", [available boolValue],
                (unsigned long)rows.count);
    }
    return 0;
}
""".replace("@PROBE_BLOCK@", probe_block)
        work = Path(tempfile.mkdtemp())
        src = work / "harness_smc.mm"
        src.write_text(main_src)
        binary = work / "harness_smc"
        cc = ["clang", "-x", "objective-c++", "-framework", "Foundation",
              "-framework", "IOKit", "-isysroot", sdk, "-o", str(binary), str(src)]
        r = sp.run(cc, capture_output=True, text=True)
        if r.returncode != 0:
            self.fail(f"harness compile failed: {r.stderr[:400]}")
        return sp.run([str(binary)], capture_output=True, text=True).returncode

    def test_probe_runs_and_returns_structure(self):
        self.assertEqual(self._compile_and_run(), 0,
                         "SMC probe must return structured result without crashing")


class MCLSMCUIContractTests(unittest.TestCase):
    """A3：UI 必须显示 SMC 通道结论与语义键，状态文案走 CLL，中英文成对。"""

    @classmethod
    def setUpClass(cls):
        cls.adv = ADV_SETTINGS_M.read_text()
        cls.summary = strip_comments(function_body(
            cls.adv, "- (NSString *)rawMeteringSMCSummary:(NSDictionary *)smc {"))

    def test_summary_reads_available_and_reason(self):
        self.assertIn('smc[@"available"]', self.summary)
        self.assertIn('smc[@"reason"]', self.summary)
        self.assertIn('CLL(@"SMC 通道不可用：%@")', self.summary)
        self.assertIn('CLL(@"未知原因")', self.summary)

    def test_summary_shows_hits_and_known_keys(self):
        self.assertIn('smc[@"key_hits"]', self.summary)
        self.assertIn('smc[@"key_count_attempted"]', self.summary)
        self.assertIn('CLL(@"SMC 通道：可用，命中 %lu/%lu 键")', self.summary)
        self.assertIn('CLL(@"芯片 DOD0")', self.summary)
        self.assertIn('CLL(@"合格点 DOD0")', self.summary)
        self.assertIn('CLL(@"PresentDOD")', self.summary)
        # 未命中/命中序都走 CLL，不允许裸字面量兜底
        self.assertIn('CLL(@"未命中")', self.summary)
        self.assertIn('CLL(@"显示序")', self.summary)
        self.assertIn('CLL(@"反转序")', self.summary)

    def test_summary_only_expands_hinted_keys(self):
        # 摘要只展开带语义标注的键，不把 68 行全量塞进弹窗
        self.assertIn('objectForKey:@"semantic_hint"', self.summary)

    def test_bilingual_smc_keys(self):
        for path in (STRINGS_EN, STRINGS_ZH):
            text = path.read_text()
            for key in ('"SMC 通道：可用，命中 %lu/%lu 键"', '"SMC 通道不可用：%@"',
                        '"芯片 DOD0"', '"合格点 DOD0"', '"PresentDOD"',
                        '"显示序"', '"反转序"', '"未命中"', '"未知原因"'):
                self.assertIn(key, text)


class MCLSMCEntitlementContractTests(unittest.TestCase):
    """A4 真机取证教训：采样代码 daemon.mm 同时编进 App 与 daemon 两个 target，
    App 进程才是 /system/bin 采样按钮的执行者。AppleSMC 的准入 entitlement 必须
    同时出现在 App 与 daemon 的签名文件里，否则 open 返回 kIOReturnNotPrivileged
    (0xe00002c2)，整条 SMC 通道不可用。"""

    ENTITLEMENT = "com.apple.private.applesmc.user-access"
    FILES = (
        "ChargeLimiter/ChargeLimiter.entitlements",          # daemon
        "ChargeLimiter/ChargeLimiter.app.entitlements",      # App（TrollStore / rootful）
        "ChargeLimiter/ChargeLimiter.app.jb.entitlements",   # App（rootless / roothide）
    )

    def test_all_signing_files_grant_smc_access(self):
        for rel in self.FILES:
            with self.subTest(file=rel):
                text = (ROOT / rel).read_text()
                self.assertIn(f"<key>{self.ENTITLEMENT}</key>", text,
                              f"{rel} 缺少 {self.ENTITLEMENT}：App/daemon 采样将返回 0xe00002c2")
                # 必须是 <true/>，空值或 false 都不放行
                self.assertRegex(text, f"<key>{self.ENTITLEMENT}</key>\\s*<true/>")

    def test_roothide_merge_grants_smc_access(self):
        # roothide 走 base + ldid -M 合并，合并文件也必须带
        text = (ROOT / "scripts/roothide.entitlements").read_text()
        self.assertIn(f"<key>{self.ENTITLEMENT}</key>", text)

    def test_app_targets_compile_daemon_sources(self):
        # 断言前提本身：daemon.mm 若不再进 App target，本合约需要重新设计
        pbx = (ROOT / "ChargeLimiter.xcodeproj/project.pbxproj").read_text()
        self.assertGreaterEqual(pbx.count("daemon.mm in Sources"), 2,
                                "daemon.mm 应同时进入多个 target（含 App）")
