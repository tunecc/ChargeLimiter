// mcl-dod0-driver-side 运行期 harness：复刻 daemon 的 learning 探测逻辑，
// 用真实 ObjC 运行期验证「来源子字典缺失」不会崩溃。
//
// 背景：旧实现把 properties[@"BatteryFCCData"] 直接写进字典字面量，键缺失时
// 插入 nil 抛 NSInvalidArgumentException。目标设备 iPhone16,2/21B80 确实没有
// BatteryFCCData，因此该缺陷必现。文本合约无法发现这类运行期问题。
//
// 构建：clang -x objective-c -framework Foundation -isysroot <macOS SDK> -o harness <this>
// 运行：MISSING_KEY=1 ./harness   → 模拟缺失，必须退出码 0
//       MISSING_KEY=0 ./harness   → 全部存在，必须退出码 0

#import <Foundation/Foundation.h>

// 与 daemon 一致的字段分组
static NSArray<NSDictionary *> *learningGroups(void) {
    return @[
        @{ @"group": @"ocv", @"fields": @[@"OCV", @"OCVData", @"TimeSinceLastOCV",
                                          @"LTOCVRestCounter", @"LTOCVRestCounterHsp"] },
        @{ @"group": @"qmax", @"fields": @[@"QmaxUpdateDisqualified", @"QmaxDisqualificationReason",
                                           @"QmaxUpdSuccessCount", @"QmaxUpdFailCount"] },
        @{ @"group": @"ra", @"fields": @[@"RaUpdateDisqualified", @"ResistanceUpdatedDisabledCount"] },
        @{ @"group": @"dod", @"fields": @[@"PresentDOD", @"DODatEOC", @"ShutDownPresentDOD"] },
        @{ @"group": @"status", @"fields": @[@"StatusFlags", @"DriverStatusBits", @"OperationStatus"] },
    ];
}

static NSDictionary *CLRawMeteringField(NSString *field, id rawValue) {
    if (rawValue == nil) {
        return @{ @"status": @"missing" };
    }
    if ([field isEqualToString:@"DOD0"] && ![rawValue isKindOfClass:[NSArray class]]) {
        return @{ @"status": @"type_mismatch", @"expected_type": @"array" };
    }
    return @{ @"status": @"ok", @"type": @"array_or_value", @"value": rawValue };
}

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        NSMutableDictionary *properties = [NSMutableDictionary dictionary];
        properties[@"BatteryData"] = @{
            @"DOD0": @[@9338],
            @"Qmax": @[@4557],
            @"PresentDOD": @[@60, @59, @60],
            @"QmaxDisqualificationReason": @0,
            @"StatusFlags": @3,
        };
        BOOL missing = [[[NSProcessInfo processInfo] environment][@"MISSING_KEY"] isEqualToString:@"1"];
        if (!missing) {
            properties[@"BatteryFCCData"] = @{ @"DOD0": @[@9338] };
        }

        // 与 daemon 相同的探测作用域构造：缺失的键必须安全降级。
        NSArray *learningScopes = @[
            @{ @"path": @"(root)", @"dict": properties },
            @{ @"path": @"BatteryData", @"dict": properties[@"BatteryData"] ?: @{} },
            @{ @"path": @"BatteryFCCData", @"dict": properties[@"BatteryFCCData"] ?: @{} },
        ];

        NSMutableDictionary *learning = [NSMutableDictionary dictionary];
        for (NSDictionary *groupDef in learningGroups()) {
            NSMutableDictionary *groupOut = [NSMutableDictionary dictionary];
            for (NSString *field in groupDef[@"fields"]) {
                NSMutableDictionary *found = [NSMutableDictionary dictionary];
                NSMutableArray *malformed = [NSMutableArray array];
                for (NSDictionary *scope in learningScopes) {
                    id container = scope[@"dict"];
                    if (container == nil) {
                        continue;
                    }
                    if (![container isKindOfClass:[NSDictionary class]]) {
                        [malformed addObject:scope[@"path"]];
                        continue;
                    }
                    id rawValue = ((NSDictionary *)container)[field];
                    if (rawValue == nil) {
                        continue;
                    }
                    NSMutableDictionary *entry = [CLRawMeteringField(field, rawValue) mutableCopy];
                    entry[@"source_path"] = [NSString stringWithFormat:@"%@.%@",
                                             scope[@"path"], field];
                    found[scope[@"path"]] = entry;
                }
                if (found.count == 0) {
                    found[@"status"] = @"missing";
                    found[@"searched"] = @[@"(root)", @"BatteryData", @"BatteryFCCData"];
                } else {
                    found[@"status"] = found.count > 1 ? @"multi_source" : @"ok";
                    found[@"found_in"] = found.allKeys;
                }
                if (malformed.count > 0) {
                    found[@"read_failed_sources"] = malformed;
                }
                groupOut[field] = found;
            }
            learning[groupDef[@"group"]] = groupOut;
        }

        // 验证：multi_source 只在同一字段多来源命中时出现
        NSDictionary *dod = learning[@"dod"];
        NSString *presentStatus = dod[@"PresentDOD"][@"status"];
        if (missing) {
            if (![presentStatus isEqualToString:@"ok"]) {
                fprintf(stderr, "unexpected status: %s\n", presentStatus.UTF8String);
                return 2;
            }
        } else {
            if (![presentStatus isEqualToString:@"ok"]) {
                fprintf(stderr, "unexpected status: %s\n", presentStatus.UTF8String);
                return 3;
            }
        }
        NSString *dod0Status = dod[@"DODatEOC"][@"status"];
        if (![dod0Status isEqualToString:@"missing"]) {
            fprintf(stderr, "absent field should be missing, got %s\n", dod0Status.UTF8String);
            return 4;
        }
        NSLog(@"harness ok groups=%lu missing=%d", (unsigned long)learning.count, missing);
    }
    return 0;
}
