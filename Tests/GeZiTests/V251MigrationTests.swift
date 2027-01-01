// GeZi for macOS —— 多网盘下载器 (Multi-cloud downloader for macOS)
// Copyright (C) 2026 Yi Yuan (Original GeZi-downloader for Windows)
// Copyright (C) 2026 sumomoshinqi (macOS native port)

import XCTest
@testable import GeZiCore
@testable import GeZiProviders
@testable import GeZiDownloadEngine

final class V251MigrationTests: XCTestCase {

    func testAccountIdentityPriorityAndComparability() {
        let fp1 = AccountIdentity.fingerprint(credential: "__uid=u12345; __pus=oldpus", accountId: nil)
        let fp2 = AccountIdentity.fingerprint(credential: "__uid=u12345; __pus=newpus", accountId: nil)
        XCTAssertEqual(fp1, "uid:u12345")
        XCTAssertTrue(AccountIdentity.comparable(fp1, fp2))
        XCTAssertTrue(AccountIdentity.isSameAccount(fp1, fp2))

        let devA = AccountIdentity.fingerprint(credential: "device_id=abc123")
        let devB = AccountIdentity.fingerprint(credential: "device_id=abc123")
        XCTAssertTrue(devA.hasPrefix("dev:"))
        XCTAssertFalse(AccountIdentity.comparable(devA, devB))

        XCTAssertTrue(AccountIdentity.isAvatarFromOtherPan(kind: .quark, url: "https://avatar.xunlei.com/1.png"))
        XCTAssertFalse(AccountIdentity.isAvatarFromOtherPan(kind: .quark, url: "https://pan.quark.cn/a.png"))
        XCTAssertTrue(AccountIdentity.isNickFromOtherPan(kind: .quark, nick: "UC网盘用户"))
    }

    func testShareProbeClassifierSeparatesDeadFromTransientAndPasscode() {
        let passErr = ShareProbeClassifier.classify(message: "提取码错误，请核对")
        XCTAssertEqual(passErr.status, .unknown)
        XCTAssertEqual(passErr.reasonKind, .passcodeWrong)

        let authErr = ShareProbeClassifier.classify(httpStatus: 401, message: "Unauthorized")
        XCTAssertEqual(authErr.status, .unknown)
        XCTAssertEqual(authErr.reasonKind, .loginRequired)

        let wafErr = ShareProbeClassifier.classify(httpStatus: 412, message: "Precondition Failed")
        XCTAssertEqual(wafErr.status, .unknown)
        XCTAssertEqual(wafErr.reasonKind, .temporarilyUnavailable)

        let dead = ShareProbeClassifier.classify(message: "分享链接已失效或已被取消")
        XCTAssertEqual(dead.status, .invalid)
        XCTAssertEqual(dead.reasonKind, .invalidShare)
    }

    func testPanLoginClassifierOnlyMarksConfirmedExpiry() {
        XCTAssertEqual(PanLoginClassifier.classify(httpStatus: 412, message: "风控").state, .unknown)
        XCTAssertEqual(PanLoginClassifier.classify(httpStatus: 429, message: "Too Many Requests").state, .unknown)
        XCTAssertEqual(PanLoginClassifier.classify(httpStatus: 503, message: "Service Unavailable").state, .unknown)
        XCTAssertEqual(PanLoginClassifier.classify(httpStatus: 401, message: "Unauthorized").state, .expired)
        XCTAssertEqual(PanLoginClassifier.classify(bizCode: "invalid_grant", message: "bad refresh").state, .expired)
    }

    func testResumePolicyToleratesEtagChangeWhenSourceKeyMatches() {
        let state = ResumeState(
            totalBytes: 1000,
            validator: "etag-cdn-node-A",
            sourceKey: SourceKeyRule.build(size: 1000, panKind: .quark, fid: "fid123"),
            chunks: [ResumeChunk(start: 0, end: 999, position: 400)]
        )
        let decision = ResumePolicy.evaluate(
            existing: state,
            expectedTotalBytes: 1000,
            expectedValidator: "etag-cdn-node-B",
            expectedSourceKey: SourceKeyRule.build(size: 1000, panKind: .quark, fid: "fid123")
        )
        switch decision {
        case .resume(let st, let validatorChanged):
            XCTAssertEqual(st.downloadedBytes, 400)
            XCTAssertTrue(validatorChanged)
        case .restart(let reason):
            XCTFail("Expected resume despite ETag rotation, got restart: \(reason)")
        }
    }

    func testLinkSnapshotEncryptsAndRoundTripsWithoutPlaintextLeak() {
        let packed = LinkSnapshot.pack(
            url: "https://dl.quark.cn/file?auth_key=secret123",
            cookie: "__pus=abc; __puus=xyz",
            referer: "https://pan.quark.cn/",
            userAgent: "GeZi-Test"
        )
        XCTAssertTrue(SecretProtector.isProtected(packed))
        XCTAssertFalse(packed.contains("secret123"))
        let unpacked = LinkSnapshot.unpack(packed)
        XCTAssertEqual(unpacked?.url, "https://dl.quark.cn/file?auth_key=secret123")
        XCTAssertEqual(unpacked?.cookie, "__pus=abc; __puus=xyz")
        XCTAssertEqual(unpacked?.referer, "https://pan.quark.cn/")
    }

    func testQuark512IndependentConcurrencyAndSpeedTier2048() {
        XCTAssertEqual(SpeedTier.overload.ceiling, 2048)
        XCTAssertEqual(PanKind.xunlei.defaultConcurrency, 8)
        // Regression test for Quark 512 -> 256 bug when downloading 2 files concurrently
        let allocs = ThreadAllocator.allocate(sizes: [500_000_000, 500_000_000], perFileCap: 512, budget: 512, concurrency: 3)
        XCTAssertEqual(allocs, [512, 512])
        // HDD clamps downward only
        XCTAssertEqual(DiskConnBudget.apply(want: 512, softCap: DiskConnBudget.softCap(diskCap: 32, tasksOnDisk: 1)), 32)
        XCTAssertEqual(DiskConnBudget.apply(want: 8, softCap: DiskConnBudget.softCap(diskCap: 32, tasksOnDisk: 1)), 8)
    }

    func testChunkSplitAccountingAndAdaptiveThrottleDetector() {
        let rec = ChunkSplitAccounting.reconcile(start: 0, position: 1200, newEnd: 999)
        XCTAssertEqual(rec.newPosition, 1000)
        XCTAssertEqual(rec.carriedBytes, 200)

        let det = AdaptiveThrottleDetector()
        _ = det.evaluate(totalBps: 20_000_000, sampled: 8, slowCount: 0, active: 8, nowMs: 1000, holdMs: 5000)
        _ = det.evaluate(totalBps: 22_000_000, sampled: 8, slowCount: 0, active: 8, nowMs: 2000, holdMs: 5000)
        // First slow round should not trigger immediately (2-round hysteresis)
        let r1 = det.evaluate(totalBps: 1_000_000, sampled: 8, slowCount: 6, active: 8, nowMs: 3000, holdMs: 5000)
        XCTAssertFalse(r1.throttled)
        // Second consecutive slow round triggers throttle
        let r2 = det.evaluate(totalBps: 900_000, sampled: 8, slowCount: 6, active: 8, nowMs: 4000, holdMs: 5000)
        XCTAssertTrue(r2.throttled)
    }

    func testPanUrlParserHashRoutePasscodeAndBaiduDetection() {
        let ref = PanUrlParser.parse("https://pan.quark.cn/s/abcd1234efgh#/list/share/0123456789abcdef0123456789abcdef?pass_code=9z8y")
        XCTAssertEqual(ref?.kind, .quark)
        XCTAssertEqual(ref?.shareId, "abcd1234efgh")
        XCTAssertEqual(ref?.startFid, "0123456789abcdef0123456789abcdef")
        XCTAssertEqual(ref?.passcode, "9z8y")

        let pri = PanUrlParser.resolvePasscode(explicitInput: "1111", parsed: ref!)
        XCTAssertEqual(pri.effective, "1111")
        let back = PanUrlParser.resolvePasscode(explicitInput: "", parsed: ref!)
        XCTAssertEqual(back.effective, "9z8y")
        XCTAssertEqual(back.backfilled, "9z8y")

        XCTAssertTrue(PanUrlParser.isUnsupportedBaiduLink("https://pan.baidu.com/s/1abcdefg"))
        XCTAssertFalse(PanUrlParser.isUnsupportedBaiduLink("https://pan.quark.cn/s/1abcdefg"))
    }

    func testLinkQualityExpiresUnixAndGitHubRedirectFallback() {
        let expSec = LinkQuality.expiresUnix("https://dl.quark.cn/a?Expires=1800000000")
        XCTAssertEqual(expSec, 1_800_000_000)
        let expMs = LinkQuality.expiresUnix("https://dl.quark.cn/a?expire=1800000000000")
        XCTAssertEqual(expMs, 1_800_000_000)

        let rel = GitHubReleaseChecker.parseTagFromRedirect("https://github.com/sumomoshinqi/GeZi-downloader-macOS/releases/tag/v2.5.2")
        XCTAssertEqual(rel?.version, UpdateVersion(major: 2, minor: 5, patch: 2))
        XCTAssertEqual(GitHubReleaseChecker.currentVersion, UpdateVersion(major: 2, minor: 5, patch: 1))
    }

    func testFileResumeStoreCrcAndArchive() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("gezi-v251-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let dest = dir.appendingPathComponent("sample.bin").path
        let snap = LinkSnapshot.pack(url: "https://example.com/file.bin")
        let state = ResumeState(
            totalBytes: 4096,
            validator: "v1",
            sourceKey: SourceKeyRule.build(size: 4096, panKind: .aliyun, fid: "f1"),
            chunks: [ResumeChunk(start: 0, end: 4095, position: 1024)],
            diagnostics: "ok",
            linkSnapshot: snap
        )
        FileResumeStore.save(state, for: dest)
        let loaded = FileResumeStore.load(for: dest)
        XCTAssertEqual(loaded?.downloadedBytes, 1024)
        XCTAssertEqual(loaded?.linkSnapshot, snap)
        XCTAssertEqual(loaded?.diagnostics, "ok")

        let archived = FileResumeStore.archive(for: dest, reason: "test")
        XCTAssertNotNil(archived)
        XCTAssertTrue(FileManager.default.fileExists(atPath: archived!))
        XCTAssertFalse(FileManager.default.fileExists(atPath: FileResumeStore.statePath(for: dest)))
    }

    func testAutoRetryPolicyAndXunleiSixFieldRecord() {
        XCTAssertFalse(AutoRetryPolicy.shouldRetry(retryable: true, roundsDone: 0, sinceFailure: 179))
        XCTAssertTrue(AutoRetryPolicy.shouldRetry(retryable: true, roundsDone: 0, sinceFailure: 180))
        XCTAssertFalse(AutoRetryPolicy.shouldRetry(retryable: true, roundsDone: 2, sinceFailure: 600))
        XCTAssertFalse(RetryPolicy.isRetryableFailure("文件长度不符，已保留文件"))

        let rec = XunleiProtocol.buildRecord(
            accessToken: "at_1234567890123456",
            refreshToken: "web_rt",
            sub: "user_99",
            deviceId: "wdi10.abcdef1234567890abcdef1234567890",
            captchaToken: "cap_1234567890123456",
            appRefreshToken: "app_rt"
        )
        let parsed = XunleiProtocol.tryParseRecord(rec)
        XCTAssertEqual(parsed?.accessToken, "at_1234567890123456")
        XCTAssertEqual(parsed?.refreshToken, "web_rt")
        XCTAssertEqual(parsed?.sub, "user_99")
        XCTAssertEqual(parsed?.appRefreshToken, "app_rt")
    }
}
