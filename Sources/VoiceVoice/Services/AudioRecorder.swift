import Foundation
import AVFoundation
import Accelerate
import CoreAudio

final class AudioRecorder {
    static let targetSampleRate: Double = 16_000
    /// Сколько звука ДО нажатия клавиши включать в диктовку (тёплый режим) — ловит
    /// слова, произнесённые одновременно с нажатием.
    private static let preRollSeconds: Double = 0.5
    /// Ёмкость кольцевого буфера тёплого режима.
    private static let ringSeconds: Double = 1.5

    /// Режимы захвата. «Тёплый» (warm) — движок работает постоянно, звук идёт в
    /// кольцевой буфер: старт диктовки мгновенный (без 0.3–1 с инициализации
    /// аудио-железа), плюс пре-ролл. Цена — постоянный индикатор микрофона macOS;
    /// управляется настройкой `instantRecordStart`.
    private enum Mode { case idle, warm, recording }
    /// Читать/менять ТОЛЬКО под bufferQueue.
    private var mode: Mode = .idle

    private var engine = AVAudioEngine()   // пересоздаётся после выключения шумоподавления
    private var converter: AVAudioConverter?
    private var converterOutputFormat: AVAudioFormat?
    private var buffer: [Float] = []
    private var ring: [Float] = []
    private let bufferQueue = DispatchQueue(label: "voicevoice.audio.buffer")
    /// ВСЕ операции с AVAudioEngine — только на этой очереди и с таймаутом
    /// (см. runEngineOp): зависший CoreAudio HAL (бесконечный опрос свойств внутри
    /// AVAudioIOUnit — наблюдалось вживую) иначе замораживает главный поток
    /// намертво: нажатия клавиши перестают обрабатываться, меню не открывается.
    private let engineQueue = DispatchQueue(label: "voicevoice.audio.engine", qos: .userInitiated)
    var isRecording: Bool { bufferQueue.sync { mode == .recording } }
    var isWarmListening: Bool { bufferQueue.sync { mode == .warm } }
    private var configChangeObserver: NSObjectProtocol?

    /// Callback fired ~10× per second with the current RMS (0..1).
    var onLevel: ((Float) -> Void)?

    func requestPermissionIfNeeded(_ completion: @escaping (Bool) -> Void) {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            completion(true)
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .audio) { granted in
                DispatchQueue.main.async { completion(granted) }
            }
        default:
            completion(false)
        }
    }

    /// Начать диктовку. Из тёплого режима — мгновенно (движок уже работает):
    /// в буфер записи попадает pre-roll из кольца (~0.5 с до нажатия) и захват
    /// продолжается без разрыва. Из холодного — прежний путь со стартом движка.
    func start() throws {
        let current = bufferQueue.sync { mode }
        switch current {
        case .recording:
            return
        case .warm:
            var preRoll = 0
            bufferQueue.sync {
                buffer = Array(ring.suffix(Int(Self.targetSampleRate * Self.preRollSeconds)))
                preRoll = buffer.count
                mode = .recording
            }
            DebugLog.log("Audio: instant start from warm engine (preRoll=\(preRoll) samples)")
        case .idle:
            // Холодный старт: до 4 с на инициализацию железа; таймаут вместо
            // вечного зависания при заклинившем HAL.
            try runEngineOp(timeout: 4) { try self.startEngineOnQueue() }
            bufferQueue.sync {
                buffer.removeAll(keepingCapacity: true)
                mode = .recording
            }
        }
    }

    func stop() -> [Float] {
        let (samples, wasRecording) = bufferQueue.sync { (buffer, mode == .recording) }
        guard wasRecording else { return [] }
        finishCapture()
        return samples
    }

    func cancel() {
        let wasRecording = bufferQueue.sync { mode == .recording }
        if wasRecording { finishCapture() }
        bufferQueue.sync { buffer.removeAll(keepingCapacity: true) }
    }

    /// После записи: либо вернуться в тёплый режим (движок продолжает работать,
    /// кольцо очищается — хвост прошлой диктовки не должен попасть в следующий
    /// pre-roll), либо полностью погасить движок.
    private func finishCapture() {
        if AppSettings.shared.instantRecordStart {
            bufferQueue.sync {
                mode = .warm
                ring.removeAll(keepingCapacity: true)
            }
        } else {
            bufferQueue.sync { mode = .idle }
            engineQueue.async { [weak self] in self?.stopEngineOnQueue() }
        }
    }

    // MARK: - Warm listening (мгновенный старт)

    /// Поднять тёплый режим: движок работает постоянно, звук идёт в кольцевой буфер.
    /// No-op без разрешения на микрофон (чтобы не дёргать TCC из фона) и при
    /// выключенной настройке.
    func startWarmListening() {
        guard AppSettings.shared.instantRecordStart else { return }
        guard AVAuthStatus.audio == .authorized else { return }
        let current = bufferQueue.sync { mode }
        guard current == .idle else { return }
        do {
            try runEngineOp(timeout: 4) { try self.startEngineOnQueue() }
            bufferQueue.sync {
                ring.removeAll(keepingCapacity: true)
                mode = .warm
            }
            DebugLog.log("Audio: warm listening started (instant record enabled)")
        } catch {
            DebugLog.log("Audio: warm listening failed — \(error.localizedDescription)")
        }
    }

    /// Погасить тёплый режим (настройку выключили / меняется устройство).
    /// Активную запись не трогает.
    func stopWarmListening() {
        let current = bufferQueue.sync { mode }
        guard current == .warm else { return }
        bufferQueue.sync {
            mode = .idle
            ring.removeAll(keepingCapacity: true)
        }
        engineQueue.async { [weak self] in self?.stopEngineOnQueue() }
        DebugLog.log("Audio: warm listening stopped")
    }

    // MARK: - Engine lifecycle

    /// Выполнить операцию с движком на engineQueue, ожидая не дольше `timeout`.
    /// При таймауте бросает ошибку (пользователь получает .error и может повторить),
    /// а вдогонку ставит в очередь уборку: если зависшая операция когда-нибудь
    /// завершится и движок окажется запущенным при mode == .idle — гасим его,
    /// чтобы микрофон не остался открытым «в никуда».
    private func runEngineOp(timeout: TimeInterval, _ op: @escaping () throws -> Void) throws {
        final class ErrorBox { var error: Error? }
        let box = ErrorBox()
        let sem = DispatchSemaphore(value: 0)
        engineQueue.async {
            do { try op() } catch { box.error = error }
            sem.signal()
        }
        if sem.wait(timeout: .now() + timeout) == .timedOut {
            DebugLog.log("Audio: engine op TIMED OUT (\(timeout)s) — аудиосистема не отвечает")
            engineQueue.async { [weak self] in
                guard let self else { return }
                let idle = self.bufferQueue.sync { self.mode == .idle }
                if idle && self.engine.isRunning { self.stopEngineOnQueue() }
            }
            throw NSError(domain: "VoiceVoice.Audio", code: 20, userInfo: [
                NSLocalizedDescriptionKey: "Аудиосистема не отвечает — попробуйте ещё раз (если повторится — перезапустите приложение)",
            ])
        }
        if let error = box.error { throw error }
    }

    /// Только с engineQueue.
    private func startEngineOnQueue() throws {
        let voiceProcessing = AppSettings.shared.noiseSuppression
        applyVoiceProcessing(voiceProcessing)
        // If the user has picked a specific input device in Settings, route engine input
        // through it. Empty/stale UID = system default — which must be re-bound
        // EXPLICITLY: a previous run may have pinned the AUHAL to a specific device,
        // and that override never expires on its own.
        let chosenUID = AppSettings.shared.inputDeviceUID
        if !chosenUID.isEmpty, let deviceID = AudioDevices.deviceID(forUID: chosenUID) {
            try setEngineInputDevice(deviceID)
        } else if !voiceProcessing, let systemDefault = AudioDevices.defaultInput() {
            // Голосовой блок сам следует за системным входом; ручная привязка ему мешает.
            try? setEngineInputDevice(systemDefault.deviceID)   // best-effort
        }

        let input = engine.inputNode
        if voiceProcessing {
            // Голосовому блоку нужен и путь вывода — без него вход не отдаёт формат.
            _ = engine.outputNode
            engine.prepare()
        }
        let inputFormat = input.inputFormat(forBus: 0)
        if voiceProcessing { DebugLog.log("Audio: вход с шумоподавлением — \(inputFormat)") }
        guard inputFormat.sampleRate > 0 else {
            throw NSError(domain: "VoiceVoice.Audio", code: 1, userInfo: [
                NSLocalizedDescriptionKey: "No active microphone input found.",
            ])
        }

        guard let outFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: Self.targetSampleRate,
            channels: 1,
            interleaved: false
        ) else {
            throw NSError(domain: "VoiceVoice.Audio", code: 2)
        }
        converterOutputFormat = outFormat
        converter = AVAudioConverter(from: Self.converterSource(for: inputFormat), to: outFormat)

        input.removeTap(onBus: 0)
        input.installTap(onBus: 0, bufferSize: 1024, format: inputFormat) { [weak self] inBuf, _ in
            self?.process(inBuf)
        }

        engine.prepare()
        try engine.start()

        // The engine silently stops itself when the input device disappears mid-
        // recording (BT headphones died, default input switched). Without this
        // observer the HUD kept showing "recording" while nothing was captured —
        // the tail of the phrase was lost with no error.
        configChangeObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil
        ) { [weak self] _ in
            self?.handleConfigurationChange()
        }
    }

    /// Только с engineQueue.
    private func stopEngineOnQueue() {
        removeConfigObserver()
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
    }

    private func removeConfigObserver() {
        if let obs = configChangeObserver {
            NotificationCenter.default.removeObserver(obs)
            configChangeObserver = nil
        }
    }

    /// Restart capture on the (possibly new) input device, preserving the audio
    /// captured so far. A short gap during the switch is unavoidable; the
    /// alternative was losing everything after the switch silently.
    private func handleConfigurationChange() {
        // На engineQueue, не на main: работа с движком при заклинившем HAL не должна
        // замораживать интерфейс.
        engineQueue.async { [weak self] in
            guard let self else { return }
            let active = self.bufferQueue.sync { self.mode != .idle }
            guard active else { return }
            DebugLog.log("Audio: engine configuration changed — restarting capture")
            let input = self.engine.inputNode
            input.removeTap(onBus: 0)
            // После reconfigure AUHAL слетает на системный вход по умолчанию —
            // выбранный в настройках микрофон нужно привязать заново, иначе захват
            // молча уезжает на другое устройство (BT-гарнитура, 16 кГц HFP, с
            // ожиданием смены профиля в сотни мс и нулями в буфере).
            let chosenUID = AppSettings.shared.inputDeviceUID
            if !chosenUID.isEmpty, let deviceID = AudioDevices.deviceID(forUID: chosenUID) {
                try? self.setEngineInputDevice(deviceID)
            }
            let inputFormat = input.inputFormat(forBus: 0)
            guard inputFormat.sampleRate > 0, let outFormat = self.converterOutputFormat else {
                DebugLog.log("Audio: no usable input after config change — capture stalled")
                return
            }
            self.converter = AVAudioConverter(from: Self.converterSource(for: inputFormat), to: outFormat)
            input.installTap(onBus: 0, bufferSize: 1024, format: inputFormat) { [weak self] inBuf, _ in
                self?.process(inBuf)
            }
            self.engine.prepare()
            do {
                try self.engine.start()
                DebugLog.log("Audio: capture restarted (rate=\(inputFormat.sampleRate))")
            } catch {
                DebugLog.log("Audio: restart after config change FAILED — \(error.localizedDescription)")
            }
        }
    }

    /// Голосовая обработка на MacBook отдаёт по каналу на каждый микрофон массива (5),
    /// и во всех один и тот же обработанный звук. AVAudioConverter сводить такую раскладку
    /// не умеет — выдаёт тишину. Поэтому конвертер строится от моно того же формата, а из
    /// буфера берётся первый канал.
    private static func converterSource(for format: AVAudioFormat) -> AVAudioFormat {
        guard format.channelCount > 1 else { return format }
        return AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: format.sampleRate,
                             channels: 1, interleaved: false) ?? format
    }

    private static func firstChannel(_ buf: AVAudioPCMBuffer) -> AVAudioPCMBuffer? {
        guard buf.format.channelCount > 1 else { return buf }
        guard let src = buf.floatChannelData,
              let fmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: buf.format.sampleRate,
                                      channels: 1, interleaved: false),
              let mono = AVAudioPCMBuffer(pcmFormat: fmt, frameCapacity: buf.frameLength),
              let dst = mono.floatChannelData else { return nil }
        mono.frameLength = buf.frameLength
        dst[0].update(from: src[0], count: Int(buf.frameLength))
        return mono
    }

    private func process(_ rawBuf: AVAudioPCMBuffer) {
        guard let converter, let outFormat = converterOutputFormat,
              let inBuf = Self.firstChannel(rawBuf) else { return }

        let ratio = outFormat.sampleRate / inBuf.format.sampleRate
        let outCapacity = AVAudioFrameCount(Double(inBuf.frameLength) * ratio + 16)
        guard let outBuf = AVAudioPCMBuffer(pcmFormat: outFormat, frameCapacity: outCapacity) else { return }

        var error: NSError?
        var supplied = false
        converter.convert(to: outBuf, error: &error) { _, status in
            if supplied {
                status.pointee = .noDataNow
                return nil
            }
            supplied = true
            status.pointee = .haveData
            return inBuf
        }

        guard error == nil,
              let ch = outBuf.floatChannelData?[0]
        else { return }

        let frames = Int(outBuf.frameLength)
        if frames == 0 { return }

        let chunk = Array(UnsafeBufferPointer(start: ch, count: frames))

        // RMS level
        var rms: Float = 0
        vDSP_rmsqv(chunk, 1, &rms, vDSP_Length(frames))
        DispatchQueue.main.async { [weak self] in
            self?.onLevel?(min(1, rms * 4))
        }

        bufferQueue.sync {
            switch mode {
            case .recording:
                buffer.append(contentsOf: chunk)
            case .warm:
                ring.append(contentsOf: chunk)
                let cap = Int(Self.targetSampleRate * Self.ringSeconds)
                if ring.count > cap { ring.removeFirst(ring.count - cap) }
            case .idle:
                break
            }
        }
    }

    var currentDurationSeconds: Double {
        bufferQueue.sync { Double(buffer.count) / Self.targetSampleRate }
    }

    /// Thread-safe snapshot of the audio captured so far, without stopping the
    /// engine. Used by the eager-streaming transcriber to decode completed chunks
    /// while recording continues.
    func currentSamples() -> [Float] {
        bufferQueue.sync { buffer }
    }

    /// Шумоподавление macOS: inputNode переключается на голосовой блок (AUVoiceProcessingIO)
    /// с подавлением шума и автоусилением. Только при остановленном движке. Приглушение
    /// чужого звука выключено — для этого есть своя настройка «Приглушать звук».
    private func applyVoiceProcessing(_ on: Bool) {
        let input = engine.inputNode
        guard input.isVoiceProcessingEnabled != on else { return }
        if !on {
            // Обратно на обычный вход движок не переключается: после
            // setVoiceProcessingEnabled(false) вход отдаёт формат 0 Гц («No active
            // microphone input found»). Голосовой блок отпускаем и берём новый движок.
            try? input.setVoiceProcessingEnabled(false)
            engine = AVAudioEngine()
            DebugLog.log("Audio: шумоподавление macOS выключено (движок пересоздан)")
            return
        }
        do {
            try input.setVoiceProcessingEnabled(on)
            if on {
                input.voiceProcessingOtherAudioDuckingConfiguration =
                    AVAudioVoiceProcessingOtherAudioDuckingConfiguration(enableAdvancedDucking: false, duckingLevel: .min)
            }
            DebugLog.log("Audio: шумоподавление macOS \(on ? "включено" : "выключено")")
        } catch {
            DebugLog.log("Audio: шумоподавление macOS — не удалось \(on ? "включить" : "выключить"): \(error.localizedDescription)")
        }
    }

    /// Отладка (`--noise-test`): по `seconds` с шумоподавлением и без, только уровни —
    /// звук никуда не сохраняется. Возвращает строки отчёта.
    func noiseTest(seconds: Double) -> [String] {
        var report: [String] = []
        for on in [false, true, false] {
            AppSettings.shared.noiseSuppression = on
            do {
                try runEngineOp(timeout: 6) { try self.startEngineOnQueue() }
            } catch {
                report.append("\(on ? "С шумоподавлением" : "Без шумоподавления"): движок не запустился — \(error.localizedDescription)")
                continue
            }
            let fmt = engine.inputNode.inputFormat(forBus: 0)
            bufferQueue.sync { buffer.removeAll(); mode = .recording }
            Thread.sleep(forTimeInterval: seconds)
            let samples = bufferQueue.sync { () -> [Float] in mode = .idle; return buffer }
            engineQueue.sync { self.stopEngineOnQueue() }
            let frame = Int(Self.targetSampleRate / 10)
            var levels: [Float] = stride(from: 0, to: max(0, samples.count - frame), by: frame).map { k in
                var sum: Float = 0
                for v in samples[k..<k + frame] { sum += v * v }
                return (sum / Float(frame)).squareRoot()
            }
            levels.sort()
            func q(_ p: Double) -> Float { levels.isEmpty ? 0 : levels[min(levels.count - 1, Int(Double(levels.count) * p))] }
            let db = { (x: Float) in x > 0 ? String(format: "%.0f дБ", 20 * log10(x)) : "тишина" }
            report.append("\(on ? "С шумоподавлением " : "Без шумоподавления"): формат \(Int(fmt.sampleRate)) Гц × \(fmt.channelCount) кан.; "
                + "фон (10%) \(db(q(0.1))), медиана \(db(q(0.5))), громкие (90%) \(db(q(0.9))); кадров \(levels.count)")
        }
        return report
    }

    /// Route `AVAudioEngine`'s inputNode through a specific CoreAudio device.
    /// Must be called before `engine.start()`.
    private func setEngineInputDevice(_ deviceID: AudioDeviceID) throws {
        guard let au = engine.inputNode.audioUnit else {
            throw NSError(domain: "VoiceVoice.Audio", code: 10, userInfo: [
                NSLocalizedDescriptionKey: "Input node has no audioUnit"
            ])
        }
        var id = deviceID
        let status = AudioUnitSetProperty(
            au,
            kAudioOutputUnitProperty_CurrentDevice,
            kAudioUnitScope_Global,
            0,
            &id,
            UInt32(MemoryLayout<AudioDeviceID>.size)
        )
        if status != noErr {
            throw NSError(domain: "VoiceVoice.Audio", code: Int(status), userInfo: [
                NSLocalizedDescriptionKey: "AudioUnitSetProperty CurrentDevice failed (\(status))"
            ])
        }
    }
}
