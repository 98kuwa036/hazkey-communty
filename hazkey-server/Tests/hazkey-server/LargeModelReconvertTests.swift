import Foundation
import KanaKanjiConverterModule
import XCTest

@testable import hazkey_server

/// 大型モデル再変換 (use_large_model_reconvert) の設定解決とフォールバックを固定する
///
/// 実モデルでの候補差し替えはステージング検証で扱い、ここでは無効時・未設定時・
/// ファイル不在時・読み込み失敗時に現在の候補リストが変わらないことを中心に検証する
final class LargeModelReconvertTests: HazkeyTestCase {

    // MARK: - 既定値と実効値

    func testDefaultProfileDisablesLargeModelReconvert() {
        let profile = HazkeyServerConfig.genDefaultConfig()
        XCTAssertTrue(profile.hasUseLargeModelReconvert)
        XCTAssertFalse(profile.useLargeModelReconvert)
        XCTAssertFalse(profile.useLargeModelReconvertEffective)
        XCTAssertEqual(profile.largeModelWeightPathEffective, "")
        XCTAssertEqual(profile.largeModelReconvertHotkey, "Control+Alt+R")
        XCTAssertEqual(profile.largeModelReconvertHotkeyEffective, "Control+Alt+R")
    }

    func testEffectiveAccessorsForMissingFields() {
        let profile = Hazkey_Config_Profile()
        XCTAssertFalse(profile.hasUseLargeModelReconvert)
        XCTAssertFalse(profile.useLargeModelReconvertEffective)
        XCTAssertEqual(profile.largeModelWeightPathEffective, "")
        XCTAssertEqual(profile.largeModelReconvertHotkeyEffective, "Control+Alt+R")
    }

    func testNormalizeFillsMissingFieldsAndPreservesEmptyHotkey() throws {
        let normalized = try HazkeyServerConfig.normalizeProfile(Hazkey_Config_Profile())
        XCTAssertFalse(normalized.useLargeModelReconvert)
        XCTAssertEqual(normalized.largeModelWeightPath, "")
        XCTAssertEqual(normalized.largeModelReconvertHotkey, "Control+Alt+R")

        var configured = HazkeyServerConfig.genDefaultConfig()
        configured.useLargeModelReconvert = true
        configured.largeModelWeightPath = "/models/nagamochi.gguf"
        configured.largeModelReconvertHotkey = ""
        let preserved = try HazkeyServerConfig.normalizeProfile(configured)
        XCTAssertTrue(preserved.useLargeModelReconvert)
        XCTAssertEqual(preserved.largeModelWeightPath, "/models/nagamochi.gguf")
        // 空文字列は無効化を表すため、既定値で上書きしない
        XCTAssertEqual(preserved.largeModelReconvertHotkey, "")
    }

    // MARK: - 右文脈の上書き

    private static func profile(rightContext: Bool, contextualMode: Bool = true)
        -> Hazkey_Config_Profile
    {
        var profile = HazkeyServerConfig.genDefaultConfig()
        profile.zenzaiRightContext = rightContext
        profile.zenzaiContextualMode = contextualMode
        return profile
    }

    func testForceRightContextBypassesRightContextSettingOnly() {
        let supported = URL(fileURLWithPath: "/models/zenz-v3.2-small.gguf")
        let unsupported = URL(fileURLWithPath: "/models/jinen-v2-small.gguf")

        // 右文脈OFFでも、上書き時は対応モデルへ右文脈が渡る
        let forced = HazkeyServerConfig.makeZenzaiV3DependentMode(
            profile: Self.profile(rightContext: false),
            leftContext: "ひだり", rightContext: "みぎ", modelURL: supported,
            forceRightContext: true)
        XCTAssertEqual(forced.rightSideContext, "みぎ")

        // 上書きなしでは従来どおり渡らない
        let unforced = HazkeyServerConfig.makeZenzaiV3DependentMode(
            profile: Self.profile(rightContext: false),
            leftContext: "ひだり", rightContext: "みぎ", modelURL: supported)
        XCTAssertNil(unforced.rightSideContext)

        // モデル対応判定は迂回しない
        let unsupportedMode = HazkeyServerConfig.makeZenzaiV3DependentMode(
            profile: Self.profile(rightContext: false),
            leftContext: "ひだり", rightContext: "みぎ", modelURL: unsupported,
            forceRightContext: true)
        XCTAssertNil(unsupportedMode.rightSideContext)

        // 文脈モードOFFも迂回しない
        let contextualOff = HazkeyServerConfig.makeZenzaiV3DependentMode(
            profile: Self.profile(rightContext: false, contextualMode: false),
            leftContext: "ひだり", rightContext: "みぎ", modelURL: supported,
            forceRightContext: true)
        XCTAssertNil(contextualOff.rightSideContext)
    }

    // MARK: - GGUF事前検査

    func testReadableGGUFFileCheck() throws {
        let root = try XCTUnwrap(temporaryDirectory)
        let gguf = root.appendingPathComponent("model.gguf")
        try Data("GGUF".utf8 + Data(repeating: 0, count: 64)).write(to: gguf)
        XCTAssertTrue(HazkeyServerConfig.isReadableGGUFFile(gguf))

        let notGGUF = root.appendingPathComponent("not-model.gguf")
        try Data("not a GGUF model".utf8).write(to: notGGUF)
        XCTAssertFalse(HazkeyServerConfig.isReadableGGUFFile(notGGUF))

        XCTAssertFalse(
            HazkeyServerConfig.isReadableGGUFFile(
                root.appendingPathComponent("missing.gguf")))
        XCTAssertFalse(HazkeyServerConfig.isReadableGGUFFile(root))
    }

    // MARK: - スナップショットの可否

    func testSnapshotUnavailableReasons() throws {
        let config = HazkeyServerConfig()
        config.currentProfile = HazkeyServerConfig.genDefaultConfig()

        // 既定は無効
        guard case .unavailable = config.makeLargeModelReconvertSnapshot() else {
            XCTFail("Expected unavailable when disabled")
            return
        }

        // 有効でもパス未設定なら使えない
        config.currentProfile.useLargeModelReconvert = true
        config.currentProfile.zenzaiEnable = true
        guard case .unavailable = config.makeLargeModelReconvertSnapshot() else {
            XCTFail("Expected unavailable without a weight path")
            return
        }

        // パスが実在しなければ使えない
        let root = try XCTUnwrap(temporaryDirectory)
        config.currentProfile.largeModelWeightPath =
            root.appendingPathComponent("missing.gguf").path
        guard case .unavailable = config.makeLargeModelReconvertSnapshot() else {
            XCTFail("Expected unavailable for a missing file")
            return
        }

        // Zenzai自体の無効化は大型経路で迂回しない
        let gguf = root.appendingPathComponent("large.gguf")
        try Data("GGUF".utf8 + Data(repeating: 0, count: 64)).write(to: gguf)
        config.currentProfile.largeModelWeightPath = gguf.path
        config.currentProfile.zenzaiEnable = false
        guard case .unavailable = config.makeLargeModelReconvertSnapshot() else {
            XCTFail("Expected unavailable when Zenzai is disabled")
            return
        }

        // バックエンドデバイスが無ければ使えない
        config.currentProfile.zenzaiEnable = true
        let devices = config.ggmlBackendDevices
        config.ggmlBackendDevices = []
        defer { config.ggmlBackendDevices = devices }
        guard case .unavailable = config.makeLargeModelReconvertSnapshot() else {
            XCTFail("Expected unavailable without a backend device")
            return
        }
    }

    // MARK: - フォールバック (現在のリスト維持)

    private func stateWithCandidateList() -> HazkeyServerState {
        let state = HazkeyServerState()
        XCTAssertEqual(state.inputChar(inputString: "a").status, .success)
        let response = state.getCandidates(is_suggest: false)
        XCTAssertEqual(response.status, .success)
        XCTAssertFalse(response.candidates.candidates.isEmpty)
        return state
    }

    func testReconvertKeepsCurrentListWhenDisabledOrUnconfigured() {
        let state = stateWithCandidateList()
        let textsBefore = state.currentCandidateList?.map(\.surfaceText)
        let resultBefore = state.currentCandidatesResult

        // 既定は無効
        let disabled = state.reconvertWithLargeModel()
        XCTAssertEqual(disabled.status, .failed)
        XCTAssertEqual(disabled.candidates, resultBefore)
        XCTAssertEqual(state.currentCandidateList?.map(\.surfaceText), textsBefore)
        XCTAssertEqual(state.largeModelReconvertSessionCount, 0)

        // 有効でもパス未設定・ファイル不在では差し替えない
        state.serverConfig.currentProfile.useLargeModelReconvert = true
        state.serverConfig.currentProfile.zenzaiEnable = true
        state.serverConfig.currentProfile.largeModelWeightPath = "/nonexistent/large.gguf"
        let missing = state.reconvertWithLargeModel()
        XCTAssertEqual(missing.status, .failed)
        XCTAssertEqual(missing.candidates, resultBefore)
        XCTAssertEqual(state.currentCandidateList?.map(\.surfaceText), textsBefore)
        XCTAssertEqual(state.largeModelReconvertSessionCount, 0)
    }

    func testReconvertKeepsCurrentListWhenModelFailsToLoad() throws {
        let state = stateWithCandidateList()
        try XCTSkipUnless(
            !state.serverConfig.ggmlBackendDevices.isEmpty,
            "A Zenzai backend is required to exercise model loading")
        let root = try XCTUnwrap(temporaryDirectory)
        // GGUFマジックだけが正しい壊れたファイルは事前検査を通り、読み込みで失敗する
        let broken = root.appendingPathComponent("broken-large.gguf")
        try Data("GGUF".utf8 + Data(repeating: 0xFF, count: 256)).write(to: broken)
        state.serverConfig.currentProfile.useLargeModelReconvert = true
        state.serverConfig.currentProfile.zenzaiEnable = true
        state.serverConfig.currentProfile.largeModelWeightPath = broken.path
        let textsBefore = state.currentCandidateList?.map(\.surfaceText)
        let resultBefore = state.currentCandidatesResult
        let composingBefore = state.composingText.value

        let response = state.reconvertWithLargeModel()

        // 辞書だけの候補へ差し替えず、現在のリストと組成を維持する
        XCTAssertEqual(response.status, .failed)
        XCTAssertEqual(response.candidates, resultBefore)
        XCTAssertEqual(state.currentCandidateList?.map(\.surfaceText), textsBefore)
        XCTAssertEqual(state.composingText.value, composingBefore)
        XCTAssertEqual(state.largeModelReconvertSessionCount, 1)
        // 訂正履歴の照合状態は大型経路では作り直さない (失敗時は元のまま)
        XCTAssertTrue(state.nagamochiTopCandidates.isEmpty)
        XCTAssertNil(state.nagamochiCandidateRequest)
    }

    func testReconvertWithoutCandidateListFails() {
        let state = HazkeyServerState()
        let response = state.reconvertWithLargeModel()
        XCTAssertEqual(response.status, .failed)
        XCTAssertEqual(state.largeModelReconvertSessionCount, 0)
    }

    // MARK: - プロトコル配線

    func testProtocolDispatchAndPerfProbeName() throws {
        let state = stateWithCandidateList()
        let handler = ProtocolHandler(state: state)
        let request = Hazkey_RequestEnvelope.with {
            $0.reconvertWithLargeModel = Hazkey_Commands_ReconvertWithLargeModel()
        }
        let response = try Hazkey_ResponseEnvelope(
            serializedBytes: handler.processProto(data: try request.serializedData()))
        // 無効時は失敗ステータスで現在のリストが返る
        XCTAssertEqual(response.status, .failed)
        XCTAssertEqual(response.candidates, state.currentCandidatesResult)
        XCTAssertEqual(
            PerfProbe.payloadType(
                .reconvertWithLargeModel(Hazkey_Commands_ReconvertWithLargeModel())),
            "reconvertWithLargeModel")
    }

    // MARK: - 学習メモリの分離

    /// 学習メモリは全セッション共有のため、専用セッションだけでは
    /// 学習済み候補が大型モデル再変換の1位に固定されてしまう。
    /// 大型モデルの要求オプションからは学習を一切外すことを固定する。
    /// (実モデルで学習固定が解けることはステージング検証で扱う)
    func testLargeModelOptionsAreIsolatedFromLearning() {
        let config = HazkeyServerConfig()
        config.currentProfile = HazkeyServerConfig.genDefaultConfig()
        config.currentProfile.useInputHistory = true
        config.currentProfile.stopStoreNewHistory = false
        var options = config.genBaseConvertRequestOptions()
        // 前提: 通常変換では学習が効く設定になっている
        XCTAssertEqual(options.learningType, .inputAndOutput)
        options.zenzaiMode.protectedLearnedWords = [
            .init(ruby: "キカン", word: "機関")
        ]

        HazkeyServerState.isolateLargeModelOptionsFromLearning(&options)

        XCTAssertEqual(options.learningType, .nothing)
        XCTAssertTrue(options.zenzaiMode.protectedLearnedWords.isEmpty)
    }
}
