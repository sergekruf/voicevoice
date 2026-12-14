import SwiftUI
import AppKit

@main
struct VoiceVoiceApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate

    var body: some Scene {
        MenuBarExtra {
            MenuBarContent()
        } label: {
            MenuBarLabel()
        }
        .menuBarExtraStyle(.menu)
    }
}

private struct MenuBarLabel: View {
    @ObservedObject private var controller = AppController.shared
    @ObservedObject private var parakeet = ParakeetTranscriber.shared
    @ObservedObject private var gigaam = GigaAMTranscriber.shared
    @ObservedObject private var settings = AppSettings.shared

    /// State of whichever engine is currently selected.
    private var engineState: Transcriber.ModelState {
        switch settings.sttEngine {
        case .parakeet: return parakeet.state
        case .gigaAM, .gigaAMv4: return gigaam.state
        }
    }

    var body: some View {
        switch controller.state {
        case .recording: Image(systemName: "mic.fill").foregroundStyle(.red)
        case .transcribing: Image(systemName: "waveform")
        case .complete: Image(systemName: "mic")
        case .error: Image(systemName: "mic.slash")
        case .idle:
            switch engineState {
            case .downloading, .loading, .notLoaded: Image(systemName: "mic.badge.plus")
            case .error: Image(systemName: "mic.slash")
            case .ready: Image(systemName: "mic")
            }
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        // Ensure we're a UIElement (no Dock icon) regardless of bundle Info.plist quirks.
        NSApp.setActivationPolicy(.accessory)

        // Скрытый отладочный режим: `VoiceVoice --transcribe-test a.wav b.wav …` —
        // прогоняет аудиофайлы через GigaAM (или Parakeet при VOICEVOICE_ENGINE=parakeet;
        // версию GigaAM — VOICEVOICE_GIGAAM_VERSION=v3/v4, по умолчанию из настроек) —
        // нарезка, стыки, склейка — без микрофона.
        if let idx = CommandLine.arguments.firstIndex(of: "--transcribe-test"),
           idx + 1 < CommandLine.arguments.count {
            let paths = Array(CommandLine.arguments[(idx + 1)...])
            Task { @MainActor in
                for path in paths {
                    do {
                        let audio = try AudioFileDecoder.decode(url: URL(fileURLWithPath: path))
                        let out = ProcessInfo.processInfo.environment["VOICEVOICE_ENGINE"] == "parakeet"
                            ? await ParakeetTranscriber.shared.transcribe(audio: audio)
                            : await GigaAMTranscriber.shared.transcribe(audio: audio)
                        print("TRANSCRIBE-TEST \((path as NSString).lastPathComponent): \(out)")
                    } catch {
                        print("TRANSCRIBE-TEST \(path): \(error.localizedDescription)")
                    }
                }
                exit(0)
            }
            return
        }

        // Скрытый отладочный режим: `VoiceVoice --handsfree-test a.wav …` — свободная
        // запись без микрофона: запись «идёт» в 8× реальном времени, куски распознаются
        // по ходу, после «остановки» сравнивается с распознаванием целиком.
        if let idx = CommandLine.arguments.firstIndex(of: "--handsfree-test"),
           idx + 1 < CommandLine.arguments.count {
            let paths = Array(CommandLine.arguments[(idx + 1)...])
            Task { @MainActor in
                let giga = GigaAMTranscriber.shared
                giga.ensureLoaded()
                while giga.state != .ready { try? await Task.sleep(nanoseconds: 200_000_000) }
                for path in paths {
                    guard let audio = try? AudioFileDecoder.decode(url: URL(fileURLWithPath: path)) else { continue }
                    let batch = await giga.transcribe(audio: audio)
                    let speed = 8.0
                    let t0 = Date()
                    giga.startPreview(samples: {
                        let n = Int(Date().timeIntervalSince(t0) * speed * AudioRecorder.targetSampleRate)
                        return Array(audio.prefix(n))
                    })
                    giga.setPreciseCommits(true)
                    let duration = Double(audio.count) / AudioRecorder.targetSampleRate
                    try? await Task.sleep(nanoseconds: UInt64(duration / speed * 1_000_000_000) + 300_000_000)
                    let t1 = Date()
                    let incremental = await giga.transcribe(audio: audio)
                    let ms = Int(Date().timeIntervalSince(t1) * 1000)
                    print("HANDSFREE-TEST \((path as NSString).lastPathComponent) \(Int(duration)) с: после стопа \(ms) мс, совпадает с целиком: \(incremental == batch)")
                    if incremental != batch { print("  целиком: \(batch)\n  по ходу: \(incremental)") }
                }
                exit(0)
            }
            return
        }

        // Скрытый отладочный режим: `VoiceVoice --seam-test` — сверка стыка аудио-кусков
        // с контекстным прогоном (Transcriber.reconcileSeam) и перенос «?».
        if CommandLine.arguments.contains("--seam-test") {
            let cases: [(String, String, String, Transcriber.SeamVerdict)] = [
                ("Скажи, как можно настроить здесь маршрутизацию?", "Трафика, чтобы зарубежные сайты шли через VPN.",
                 "Скажи, как можно настроить здесь маршрутизацию трафика, чтобы зарубежные сайты шли через VP",
                 .continuation(left: "Скажи, как можно настроить здесь маршрутизацию",
                               right: "трафика, чтобы зарубежные сайты шли через VPN.", removedQuestion: true)),
                ("Девушка бежит по набережной в этой ветровке.", "В одном из городов России, и мне понравился цвет.",
                 "...девушка бежит по набережной в этой ветровке в одном из городов России, и мне очень",
                 .continuation(left: "Девушка бежит по набережной в этой ветровке",
                               right: "в одном из городов России, и мне понравился цвет.", removedQuestion: false)),
                ("Российские сайты, типа Ozon.", "Wildberries, How и другие магазины шли напрямую",
                 "российские сайты, типа Ozon, Wildberries, How и другие",
                 .continuation(left: "Российские сайты, типа Ozon,",
                               right: "Wildberries, How и другие магазины шли напрямую", removedQuestion: false)),
                ("Включая акты и счета за прошлый месяц.", "Завтра утром отправим оригиналы.",
                 "включая акты и счета за прошлый месяц. Завтра утром отправим оригиналы курьером", .boundary),
                ("Ты придёшь туда к десяти утра?", "Если нет, напиши заранее.",
                 "Ты придёшь туда к 10:00 утра? Если нет, напиши мне заранее", .boundary),
                // Слово у стыка распознано вторым прогоном чуть иначе, оба соседа совпали.
                ("Настроить здесь маршрутизацию?", "Трафика, чтобы сайты шли",
                 "настроить здесь маршрутизации трафика, чтобы сайты шли",
                 .continuation(left: "Настроить здесь маршрутизацию", right: "трафика, чтобы сайты шли",
                               removedQuestion: true)),
                ("Выйти на маркетплейсы Ozon.", "Wildberres и Яндекс Маркет одновременно",
                 "выйти на маркетплейсы Ozon, Wildberrieces и ЯндексМаркет одновременно",
                 .continuation(left: "Выйти на маркетплейсы Ozon,", right: "Wildberres и Яндекс Маркет одновременно",
                               removedQuestion: false)),
                // Созвучное слово, но сосед совпал только один — не трогаем.
                ("Настроить здесь маршрутизацию?", "Трафика, чтобы сайты шли",
                 "как настроить маршрутизации трафика и сайты", .unmatched),
                // Знака на стыке нет, заглавная — артефакт начала окна: в контексте строчная.
                ("Можно сильно всё это дело", "Прокачать по удобству и функционалу",
                 "получить от тебя обратную связь, то можно сильно всё это дело прокачать по удобству",
                 .continuation(left: "Можно сильно всё это дело", right: "прокачать по удобству и функционалу",
                               removedQuestion: false)),
                // Знака нет, но это имя — в контексте тоже заглавная, регистр остаётся.
                ("Вчера долго говорил с", "Сергеем про поставку",
                 "вчера долго говорил с Сергеем про поставку и сроки",
                 .continuation(left: "Вчера долго говорил с", right: "Сергеем про поставку", removedQuestion: false)),
                // Совпала только пара без соседей — случайность, не трогаем.
                ("Потом поедем в офис.", "В понедельник созвонимся.", "и офис в пятницу", .unmatched),
            ]
            var ok = 0
            for (left, right, context, expected) in cases {
                let got = Transcriber.reconcileSeam(left: left, right: right, context: context)
                if got == expected { ok += 1 }
                print("\(got == expected ? "PASS" : "FAIL")  «\(left) | \(right)» → \(got)"
                      + (got == expected ? "" : "\n      ожидалось: \(expected)"))
            }
            let moves: [(String, String, Bool)] = [
                ("трафика, чтобы сайты шли напрямую. Потом проверим.", "трафика, чтобы сайты шли напрямую? Потом проверим.", true),
                ("сайты шли через ozon.ru и 10.5 раз", "сайты шли через ozon.ru и 10.5 раз", false),
                ("напиши заранее! Потом созвонимся.", "напиши заранее! Потом созвонимся.", true),
            ]
            for (input, expected, expectedDone) in moves {
                let got = Transcriber.moveQuestionMark(into: input)
                let pass = got.text == expected && got.done == expectedDone
                if pass { ok += 1 }
                print("\(pass ? "PASS" : "FAIL")  перенос «?»: \(got.text) (done=\(got.done))")
            }
            print("\nверно: \(ok)/\(cases.count + moves.count)")
            exit(0)
        }

        // Скрытый отладочный режим: `VoiceVoice --question-test` — потерянный «?»
        // (PunctuationFixer.restoreQuestionMarks) на контрольных фразах; с `history` —
        // ещё и все места в истории, где шаг поставил бы «?».
        if let idx = CommandLine.arguments.firstIndex(of: "--question-test") {
            let cases: [(String, String)] = [
                // Вопросы из истории диктовок.
                ("Ребята сфоткали эти две модели. Что-то ещё было или это всё",
                 "Ребята сфоткали эти две модели. Что-то ещё было или это всё?"),
                ("А ты можешь сделать не одним файлом, а тремя отдельными файлами и каждый формата A4",
                 "А ты можешь сделать не одним файлом, а тремя отдельными файлами и каждый формата A4?"),
                ("А ты можешь на этом баннере просто логотип сделать красным.",
                 "А ты можешь на этом баннере просто логотип сделать красным?"),
                ("Так ли это? Какие модели мы можем изготовить. Я их добавлю на баннер.",
                 "Так ли это? Какие модели мы можем изготовить? Я их добавлю на баннер."),
                ("можем ли мы данные позиции продать немножко в убыток", "можем ли мы данные позиции продать немножко в убыток?"),
                ("Ты можешь взять за основу этот постер и сделать 3 варианта,",
                 "Ты можешь взять за основу этот постер и сделать 3 варианта?"),
                // Вопросы, которых нет в истории.
                ("Сколько коробок осталось на складе", "Сколько коробок осталось на складе?"),
                ("Подскажи, где найти отчёт по продажам.", "Подскажи, где найти отчёт по продажам?"),
                ("Мы успеем отгрузить до конца недели или нет", "Мы успеем отгрузить до конца недели или нет?"),
                ("Сможешь посмотреть макет до вечера", "Сможешь посмотреть макет до вечера?"),
                ("Отправил счёт, верно", "Отправил счёт, верно?"),
                // Утверждения с «вопросительными» словами — не трогать; в конце точка.
                ("Нужно обновить логотип", "Нужно обновить логотип."),
                ("Можно сделать PNG.", "Можно сделать PNG."),
                ("Когда придёт машина, позвони мне.", "Когда придёт машина, позвони мне."),
                ("Как только закончишь, отправь отчёт", "Как только закончишь, отправь отчёт."),
                ("Как в прошлый раз, нет никакой детализации.", "Как в прошлый раз, нет никакой детализации."),
                ("Что-то здесь не так, нужно доработать", "Что-то здесь не так, нужно доработать."),
                ("Я не знаю, будет ли он завтра.", "Я не знаю, будет ли он завтра."),
                ("Вряд ли успеем до пятницы.", "Вряд ли успеем до пятницы."),
                ("Ты, кстати, можешь просто бота просить отслеживать слоты.",
                 "Ты, кстати, можешь просто бота просить отслеживать слоты."),
                ("Можешь не торопиться, это не срочно.", "Можешь не торопиться, это не срочно."),
                ("Сколько бы ни стоило, берём.", "Сколько бы ни стоило, берём."),
                ("Что касается цен, их обновим завтра.", "Что касается цен, их обновим завтра."),
                // Уже стоящие знаки не трогаются.
                ("Ты придёшь завтра? Отлично!", "Ты придёшь завтра? Отлично!"),
                ("Ну и дела…", "Ну и дела…"),
            ]
            var ok = 0
            for (input, expected) in cases {
                let got = PunctuationFixer.restoreQuestionMarks(input)
                if got == expected { ok += 1 }
                print("\(got == expected ? "PASS" : "FAIL")  \(got)\(got == expected ? "" : "\n      ожидалось: \(expected)")")
            }
            print("\nверно: \(ok)/\(cases.count)")
            if idx + 1 < CommandLine.arguments.count, CommandLine.arguments[idx + 1] == "history" {
                print("\n=== история: где шаг поставил бы «?» ===")
                for r in HistoryStore.shared.recent(limit: 1000) {
                    let fixed = PunctuationFixer.restoreQuestionMarks(r.finalText)
                    let before = r.finalText.filter { $0 == "?" }.count, after = fixed.filter { $0 == "?" }.count
                    if after > before { print("  \(fixed)") }
                }
            }
            exit(0)
        }

        // Скрытый отладочный режим: `VoiceVoice --merge-test` — склейка продолжений
        // после точки и вопросительного знака (PunctuationFixer.mergeContinuationClauses).
        if CommandLine.arguments.contains("--merge-test") {
            let cases: [(String, String)] = [
                ("Почему в последней фразе перед последним предложением поставилась точка? Хотя по смыслу это целое предложение.",
                 "Почему в последней фразе перед последним предложением поставилась точка, хотя по смыслу это целое предложение?"),
                ("Сделаем завтра. Хотя можно и сегодня.", "Сделаем завтра, хотя можно и сегодня."),
                ("Отправил заявку. Потому что срок горит.", "Отправил заявку, потому что срок горит."),
                ("Добавь фильтр. Чтобы он не терялся при возврате.", "Добавь фильтр, чтобы он не терялся при возврате."),
                ("Там заложена маржинальность. Но покупатель увидит цену на комплект.",
                 "Там заложена маржинальность, но покупатель увидит цену на комплект."),
                ("Почему ушёл? Потому что устал.", "Почему ушёл? Потому что устал."),
                ("Ты придёшь? Если нет, напиши.", "Ты придёшь? Если нет, напиши."),
                ("Договорились! Хотя сроки жмут.", "Договорились! Хотя сроки жмут."),
                ("Хотя это неважно.", "Хотя это неважно."),
                ("Проверь остатки. Вопрос закрыт?", "Проверь остатки. Вопрос закрыт?"),
                ("Сделай отчёт. Отправь его Николаю.", "Сделай отчёт. Отправь его Николаю."),
            ]
            var ok = 0
            for (input, expected) in cases {
                let got = PunctuationFixer.mergeContinuationClauses(input)
                if got == expected { ok += 1 }
                print("\(got == expected ? "PASS" : "FAIL")  \(got)\(got == expected ? "" : "\n      ожидалось: \(expected)")")
            }
            print("\nверно: \(ok)/\(cases.count)")
            let yandex: [(String, String)] = [
                ("Это метатег от Яндекс. Метрики. И подскажу теперь", "Это метатег от Яндекс Метрики, и подскажу теперь."),
                ("Как дать тебе доступ к Яндекс. Метрике, чтобы ты вытаскивал", "Как дать тебе доступ к Яндекс Метрике, чтобы ты вытаскивал."),
                ("на Ozon, Wildberries или Яндекс.Маркет.", "на Ozon, Wildberries или Яндекс Маркет."),
                ("Положи в Яндекс. Диск и Яндекс.Go", "Положи в Яндекс Диск и Яндекс Go."),
                ("Я работаю в Яндекс. Мне там нравится.", "Я работаю в Яндекс. Мне там нравится."),
                ("Зашёл в Яндекс. Картошку купил.", "Зашёл в Яндекс. Картошку купил."),
                ("Настроены на Яндекс Маркет", "Настроены на Яндекс Маркет."),
            ]
            var yok = 0
            for (input, expected) in yandex {
                let got = PunctuationFixer.restoreQuestionMarks(
                    PunctuationFixer.mergeContinuationClauses(PunctuationFixer.joinYandexServices(input)))
                if got == expected { yok += 1 }
                print("\(got == expected ? "PASS" : "FAIL")  \(got)\(got == expected ? "" : "\n      ожидалось: \(expected)")")
            }
            print("\nЯндекс: \(yok)/\(yandex.count)")
            // Склейка ложного стыка: «?» правого куска, начатого с вопросительного слова.
            let seams: [(String, String, String)] = [
                ("Эти три можно либо удалить, либо скинуть ему данные по тому,", "сколько корабов и что на каком едет?",
                 "сколько корабов и что на каком едет."),
                ("Сам заполнит пропуск, и тогда ему дадите,", "какая коробка на каком полите. Он создаст места?",
                 "какая коробка на каком полите. Он создаст места?"),
                ("Подскажи, пожалуйста,", "сколько коробов едет в этой поставке?", "сколько коробов едет в этой поставке?"),
                ("Как ты думаешь,", "когда приедет машина?", "когда приедет машина?"),
                ("Не знаю, можно ли,", "что-то поменять?", "что-то поменять?"),
                ("Напиши ему про то,", "как мы это сделали? Потом отправь.", "как мы это сделали. Потом отправь."),
                ("Мы посмотрели отчёт,", "там всё верно?", "там всё верно?"),
                ("Лучше копировать всё целиком и настраивать,", "кому этот бэкап отправлять? Можно на Антона.",
                 "кому этот бэкап отправлять. Можно на Антона."),
                // Прямой вопрос, приклеенный запятой: левая часть придаточным не управляет.
                ("Там у нас перечислены водители,", "куда их можно перенести, чтобы это не занимало место?",
                 "куда их можно перенести, чтобы это не занимало место?"),
                ("Вопрос следующий: если я установлю тебя как агента на этот сервер,", "что это мне даст в текущей конфигурации?",
                 "что это мне даст в текущей конфигурации?"),
                ("Типа, что мы в чём-то виноваты? Или", "что вы хотели узнать или спросить?", "что вы хотели узнать или спросить?"),
            ]
            var sok = 0
            for (left, right, expected) in seams {
                let got = PunctuationFixer.demoteSeamQuestion(left: left, right: right)
                if got == expected { sok += 1 }
                print("\(got == expected ? "PASS" : "FAIL")  \(left) | \(got)\(got == expected ? "" : "\n      ожидалось: \(expected)")")
            }
            print("\nСтык с вопросом: \(sok)/\(seams.count)")
            exit(0)
        }

        // Скрытый отладочный режим: `VoiceVoice --diff-test` — что попадёт в словарь
        // при правке распознанного текста (путь Edit & Learn: raw → final).
        if CommandLine.arguments.contains("--diff-test") {
            let cases: [(String, String, String)] = [
                ("Найди бота вент система по Ozon", "Найди бота Вентсистема по Ozon",
                 "вент система → Вентсистема"),
                ("Перейти в колонку и того", "Перейти в колонку итого", "и того → итого"),
                ("Проверь фрисовые шапки", "Проверь флисовые шапки", "фрисовые → флисовые"),
                ("Отправь на ля моду сегодня", "Отправь на Lamoda сегодня", "ля моду → Lamoda"),
                ("Посчитай себе с товара", "Посчитай себестоимость товара", "себе с → себестоимость"),
                ("Если есть пожелание, какое-то хотелки", "Если есть пожелание и какие-то хотелки",
                 "какое-то → и какие-то (без запятой)"),
                ("Мне нужно подумать механизм как это сделать",
                 "Надо придумать способ реализации", "(переписывание — не одна пара)"),
            ]
            for (raw, final, expect) in cases {
                let signals = CorrectionLearner.extract(raw: raw, applied: raw, final: final,
                                                        autoApplied: [])
                let got = signals.confirmations
                    .map { "«\($0.wrong)» → «\($0.right)»" }.joined(separator: ", ")
                print("ожидалось \(expect)\n  получено: \(got.isEmpty ? "(ничего)" : got)")
            }
            exit(0)
        }

        // Скрытый отладочный режим: `VoiceVoice --learn-test` — прогоняет контрольные
        // пары через фильтр захвата автословаря (какие правки попадут в словарь).
        if CommandLine.arguments.contains("--learn-test") {
            let good = [("фрисовые", "флисовые"), ("обс", "ФБС"), ("клуд", "Клод"),
                        ("валберес", "вайлдберриз"), ("влк", "в ЛК"), ("пеке", "ПЭК"),
                        ("чпек", "jpg"), ("сейлеры", "селлеры"), ("здэк", "СДЭК"),
                        ("клод код", "Claude Code"), ("vik", "week"), ("roater", "router"),
                        ("setch", "search"), ("опус", "opus"), ("саннет", "sonnet"),
                        ("орке", "orca"), ("икс эмэль", "xml"), ("landing", "лендинг")]
            let bad = [("боты", "бота"), ("задаче", "задачам"), ("листа", "к листу"),
                       ("упакуют", "пакуют"), ("обновить", "Обнови"), ("настроено", "настроен"),
                       ("поехала", "поехало"), ("кода", "когда"), ("себе", "себес"),
                       ("сегодняшние", "сегодняшнего"), ("аппаратном", "платном"),
                       ("какое-то", "и какие-то"), (", какое-то", "и какие-то"),
                       ("deploy", "release"), ("token", "secret"),
                       ("doom", "здание"), ("Opus", "антропик"), ("Content", "конетнт"),
                       ("роутер", "rou"), ("моём Google-аккаунте", "Ozon'"),
                       ("влази делал", "влазил"), ("m4", "AM4"), ("cloud", "Claude"),
                       ("ВБС", "ВБ с")]
            let w = TextChangeWatcher.shared
            var ok = 0
            print("=== ДОЛЖНЫ учиться (ослышки) ===")
            for (a, b) in good {
                let learn = w.isLearnable(wrong: a, right: b)
                if learn { ok += 1 }
                print("  \(learn ? "учим  " : "ПРОПУСК") «\(a)» → «\(b)»")
            }
            print("=== НЕ должны учиться (контекстные правки) ===")
            for (a, b) in bad {
                let learn = w.isLearnable(wrong: a, right: b)
                if !learn { ok += 1 }
                print("  \(learn ? "УЧИМ!!" : "отсеян") «\(a)» → «\(b)»")
            }
            print("\nверно: \(ok)/\(good.count + bad.count)")
            exit(0)
        }

        // Скрытый отладочный режим: `VoiceVoice --dict-sim` — что словарь правок делает
        // с текстами из истории: точные замены и отдельно — добавленные нечётким сравнением.
        // Скрытый отладочный режим: `VoiceVoice --inflect-test` — примеры переноса
        // окончаний в правках словаря и разница «с переносом / без» на выходе движка
        // по архиву recordings/ (ваш словарь и настройки нечёткого сравнения).
        if CommandLine.arguments.contains("--inflect-test") {
            let cases: [(String, String, String, String?)] = [
                ("Серимханова", "серимханов", "Селимханов", "Селимханова"),
                ("серимханову", "серимханов", "Селимханов", "Селимханову"),
                ("каттриджам", "каттридж", "картридж", "картриджам"),
                ("дефизорах", "дефизоров", "диффузоров", "диффузорах"),
                ("лемоды", "лемода", "лямода", "лямоды"),
                ("лемод", "лемода", "лямода", "лямод"),
                ("серимхан", "серимханов", "Селимханов", nil),   // обрубок, не форма
                ("Антона", "антон", "Азон", nil),                 // настоящее слово
                ("сдэка", "sdec", "СДЭК", nil),                   // аббревиатура
                ("клода", "клод", "Claude", nil),                 // латиница не склоняется
                ("серимханов", "серимханов", "Селимханов", nil),  // та же форма — обычное правило
                ("аквадела", "акваделы", "аквадело", nil),       // к гласной окончание не приставить
                ("аквадела", "аqвадело", "Аквадело", nil),       // несклоняемое
                ("кебабро", "кебабро", "кебабру", nil),
                ("аквадела", "аквадилу", "акваделу", nil),       // уже совпало — не правка
                ("микроностями", "микробности", "микронности", "микронностями"),
            ]
            var failed = 0
            let forms: [(String, String, Bool)] = [
                ("Селимханову", "Селимханов", true), ("картриджам", "картриджей", true),
                ("аквадела", "аквадело", false), ("Селимхан", "Селимханов", false), ("Claude", "Claude", false),
            ]
            for (token, right, expected) in forms where CorrectionApplier.isForm(token, of: right) != expected {
                failed += 1
                print("FAIL isForm(\(token), of: \(right)) ≠ \(expected)")
            }
            for (token, wrong, right, expected) in cases {
                let got = CorrectionApplier.inflected(token, wrong: wrong, right: right, threshold: 0.15)
                let ok = got == expected
                if !ok { failed += 1 }
                print("\(ok ? "OK  " : "FAIL") \(token) [\(wrong) → \(right)] → \(got ?? "—") (ждали \(expected ?? "—"))")
            }
            let dir = AppPaths.appSupportDir.appendingPathComponent("recordings")
            let files = ((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? [])
                .filter { $0.hasSuffix(".json") }.sorted()
            var changed = 0
            for f in files {
                guard let data = try? Data(contentsOf: dir.appendingPathComponent(f)),
                      let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let engine = obj["engineText"] as? String, !engine.isEmpty else { continue }
                let before = CorrectionApplier.shared.apply(to: engine, inflect: false)
                let after = CorrectionApplier.shared.apply(to: engine, inflect: true)
                guard before.text != after.text else { continue }
                changed += 1
                let b = Set(before.substitutions.map { "\($0.wrong)→\($0.output)" })
                let diff = after.substitutions.filter { !b.contains("\($0.wrong)→\($0.output)") }
                    .map { "«\($0.wrong)» → «\($0.output)» (правило → «\($0.right)»)" }
                print("DIFF \(f): \(diff.joined(separator: "; "))")
                print("     без: \(before.text.prefix(150))")
                print("     с:   \(after.text.prefix(150))")
            }
            print("INFLECT-TEST: примеры \(cases.count - failed)/\(cases.count), изменилось \(changed) из \(files.count) записей")
            exit(failed == 0 ? 0 : 1)
        }

        // Скрытый отладочный режим: `VoiceVoice --number-test` — обработка чисел (NumberNormalizer).
        if CommandLine.arguments.contains("--number-test") {
            let cases: [(String, String)] = [
                ("по номеру: 8 906 805-21-77.", "по номеру: 8 906 805-21-77"),
                ("звони +7 906 805 21 77 после обеда", "звони +7 906 805 21 77 после обеда"),
                ("номер 8 (906) 805-21-77", "номер 8 (906) 805-21-77"),
                ("Переведи 23 500 рублей", "Переведи 23500 рублей"),
                ("итого 1 425 689 и ещё 3 500", "итого 1425689 и ещё 3500"),
                ("в 2024 году", "в 2024 году"),
                ("артикул 8 906 и 7 200 штук", "артикул 8906 и 7200 штук"),
                ("ООО «Ромашка», ИНН 77070838 93, оплатить", "ООО «Ромашка», ИНН 7707083893, оплатить"),
                ("ИНН: 6619 0232 4225", "ИНН: 661902324225"),
                ("БИК 044 525 974, к/с 30101 81014 52500 00974", "БИК 044525974, к/с 30101810145250000974"),
                ("р/с 4080 2810 9000 0340 0881", "р/с 40802810900003400881"),
                ("ОГРНИП 322665800 115274", "ОГРНИП 322665800115274"),
                ("ИНН 7707083893 2 раза", "ИНН 7707083893 2 раза"),
                ("инн 12 34 и ещё", "инн 12 34 и ещё"),
                ("а расчётный счёт: 40 80 28 10. 9000 03 40 08 81.", "а расчётный счёт: 40802810900003400881"),
                ("ИНН 7707083893. 2 раза", "ИНН 7707083893. 2 раза"),
            ]
            var ok = 0
            for (input, expected) in cases {
                let got = NumberNormalizer.normalize(input)
                if got == expected { ok += 1 }
                print("\(got == expected ? "PASS" : "FAIL")  \(got)\(got == expected ? "" : "\n      ожидалось: \(expected)")")
            }
            let addresses: [(String, String)] = [
                ("Зайди на сайт Ozon точка ру слэш селлер, потом в раздел", "Зайди на сайт ozon.ru/seller, потом в раздел"),
                ("Пиши на инфо собака токаревлаб точка ру.", "Пиши на info@tokarevlab.ru."),
                ("почта ivan точка petrov собака gmail точка com", "почта ivan.petrov@gmail.com"),
                ("адрес токарев дефис лаб точка ру", "адрес tokarev-lab.ru"),
                ("лендинг на voicevoice точка vectrolab точка ру", "лендинг на voicevoice.vectrolab.ru"),
                ("сайт президент точка рф", "сайт президент.рф"),
                ("Это ключевая точка роста.", "Это ключевая точка роста."),
                ("Поставь точку. Точка, нет, запятая", "Поставь точку. Точка, нет, запятая"),
                ("уже готовый ozon.ru/seller", "уже готовый ozon.ru/seller"),
                ("Лэндинг лежит на voice voice точка векторлаб точка ру, а админка на admin точка векторалаб точка ру слэш логин.",
                 "Лэндинг лежит на voicevoice.vectrolab.ru, а админка на admin.vectrolab.ru/login."),
                ("Зайди на Open AI точка ком", "Зайди на openai.com"),
                ("админка на admin точка вектор-лаб точка ру", "админка на admin.vectrolab.ru"),
                ("сайт токарев-лаб точка ру", "сайт tokarev-lab.ru"),
                ("Ссылка на документацию: docs точка vectrolab точка ru slash api.", "Ссылка на документацию: docs.vectrolab.ru/api."),
                ("Мой рабочий адрес: Сергей, 20 26, собака Яндекс точка ру.", "Мой рабочий адрес: sergey2026@yandex.ru."),
                ("у меня 2 собаки и сайт ozon точка ру", "у меня 2 собаки и сайт ozon.ru"),
                ("напиши на почту сергей точка токарев собака gmail точка com", "напиши на почту sergey.tokarev@gmail.com"),
            ]
            for (input, expected) in addresses {
                let got = SpokenAddress.assemble(input)
                if got == expected { ok += 1 }
                print("\(got == expected ? "PASS" : "FAIL")  \(got)\(got == expected ? "" : "\n      ожидалось: \(expected)")")
            }
            let terms: [(String, String)] = [
                ("как настроить выгрузку из один с в Яндекс Маркет, хотя", "как настроить выгрузку из 1С в Яндекс Маркет, хотя"),
                ("работаю в один эске каждый день", "работаю в 1С каждый день"),
                ("Один эска опять зависла", "1С опять зависла"),
                ("загрузили в один эс, и всё", "загрузили в 1С, и всё"),
                ("данные для 1 с и для сайта", "данные для 1С и для сайта"),
                ("перенесём на один с.", "перенесём на 1С."),
                ("выгрузка в одинэс", "выгрузка в 1С"),
                ("Они пришли в один с ним день", "Они пришли в один с ним день"),
                ("один с другим не связан", "один с другим не связан"),
                ("на один с половиной метра", "на один с половиной метра"),
                ("через один эску", "через 1С"),
            ]
            for (input, expected) in terms {
                let got = TermFixer.fix(input)
                if got == expected { ok += 1 }
                print("\(got == expected ? "PASS" : "FAIL")  \(got)\(got == expected ? "" : "\n      ожидалось: \(expected)")")
            }
            print("\nверно: \(ok)/\(cases.count + addresses.count + terms.count)")
            exit(0)
        }

        // Скрытый отладочный режим: `VoiceVoice --dict-apply файл` — применяет словарь правок
        // к строкам вида «TRANSCRIBE-TEST id.wav: текст» (вывод --transcribe-test) и печатает
        // каждую замену с исходным куском: так видно правила, которые портят верный текст
        // новой модели.
        if let idx = CommandLine.arguments.firstIndex(of: "--dict-apply"), idx + 1 < CommandLine.arguments.count {
            let lines = (try? String(contentsOfFile: CommandLine.arguments[idx + 1], encoding: .utf8))?
                .split(separator: "\n").map(String.init) ?? []
            for line in lines {
                guard let colon = line.range(of: ".wav: ") else { continue }
                let id = String(line[..<colon.lowerBound]).replacingOccurrences(of: "TRANSCRIBE-TEST ", with: "")
                let text = String(line[colon.upperBound...])
                let res = CorrectionApplier.shared.apply(to: text, fuzzy: AppSettings.shared.fuzzyMatching)
                guard !res.substitutions.isEmpty else { continue }
                let src = Tokenizer.tokenize(text).filter(\.isWord).map(\.text)
                let dst = Tokenizer.tokenize(res.text).filter(\.isWord).map(\.text)
                let ops = DiffEngine.diff(Tokenizer.tokenize(text).filter(\.isWord), Tokenizer.tokenize(res.text).filter(\.isWord))
                var changes: [String] = []
                var i = 0
                for op in ops {
                    switch op {
                    case .equal: i += 1
                    case .delete(let t): changes.append("«\(t.text)» → ∅"); i += 1
                    case .insert(let t): changes.append("∅ → «\(t.text)»")
                    case .replace(let a, let b): changes.append("«\(a.text)» → «\(b.text)»"); i += 1
                    }
                }
                _ = (src, dst)
                for s in res.substitutions {
                    print("DICT \(id)\t\(s.fuzzy ? "нечётко" : "точно")\t\(s.wrong)\t\(s.right)\t\(changes.joined(separator: "; "))\t\(text)")
                }
            }
            exit(0)
        }

        if CommandLine.arguments.contains("--dict-sim") {
            for r in HistoryStore.shared.recent(limit: 1000).reversed() {
                let exact = CorrectionApplier.shared.apply(to: r.rawText, fuzzy: false)
                let full = CorrectionApplier.shared.apply(to: r.rawText, fuzzy: true)
                for s in exact.substitutions { print("ТОЧНО  «\(s.wrong)» → «\(s.right)»") }
                for s in full.substitutions where s.fuzzy {
                    let words = full.text.split(separator: " ")
                    let pos = min(max(0, s.positionInOutput / 2), words.count)
                    let ctx = words[max(0, pos - 3)..<min(words.count, pos + 3)].joined(separator: " ")
                    print("НЕЧЁТКО по «\(s.wrong)» → «\(s.right)»   …\(ctx)…")
                    print("        было: \(r.rawText.prefix(160))")
                }
            }
            exit(0)
        }

        // Скрытый отладочный режим: `VoiceVoice --screenmatch-test` — поиск отправленного
        // сообщения среди строк, распознанных на снимке (ScreenLearner.bestMatch), без снимка.
        if CommandLine.arguments.contains("--screenmatch-test") {
            let pasted = "Эти три можно либо удалить, либо скинуть ему данные по тому, сколько корабов и что на каком едет."
            let screen: [(text: String, confidence: Float)] = [
                ("Селимханов Азим", 0.9), ("12:04", 0.8), ("Привет, по поставке на Коледино всё готово?", 0.95),
                ("Эти три можно либо удалить, либо скинуть ему", 0.97),
                ("данные по тому, сколько коробов и что на каком", 0.96), ("едет.", 0.9), ("12:06 ✓✓", 0.7),
                ("Написать сообщение...", 0.9),
            ]
            if let m = ScreenLearner.bestMatch(pasted: pasted, lines: screen) {
                print("MATCH сходство \(String(format: "%.2f", m.score)): «\(m.text)»")
                print("MATCH правки: \(TextChangeWatcher.editBlocks(pasted: pasted, edited: m.text))")
            } else { print("MATCH не найдено") }
            // Правка в последнем и первом слове сообщения, за ним — время отправки.
            for (p, lines) in [
                ("Надо будет проверить интеграцию через VIK.",
                 [("Надо будет проверить интеграцию через VK.", Float(0.95)), ("13:37 ✓✓", Float(0.7)), ("Ок, гляну", Float(0.9))]),
                ("Клот, посмотри переписку с Аней в чате поддержки.",
                 [("12:01", Float(0.8)), ("Claude, посмотри переписку с Аней в чате поддержки.", Float(0.95)), ("12:02", Float(0.8))]),
            ] {
                if let m = ScreenLearner.bestMatch(pasted: p, lines: lines) {
                    print("MATCH край: «\(m.text)» → \(TextChangeWatcher.editBlocks(pasted: p, edited: m.text))")
                } else { print("MATCH край: не найдено") }
            }
            let other: [(text: String, confidence: Float)] = [("Совсем другой текст про погоду и обед", 0.9)]
            print("MATCH чужой текст: \(ScreenLearner.bestMatch(pasted: pasted, lines: other) == nil ? "не найдено — верно" : "НАЙДЕНО — ошибка")")
            exit(0)
        }

        // Скрытый отладочный режим: `VoiceVoice --screenlearn-test "вставленный текст" only=<bundle id>`
        // — через 3 с снимает окно указанного приложения (оно должно быть впереди),
        // распознаёт и печатает найденные правки. Без записи в словарь.
        if let idx = CommandLine.arguments.firstIndex(of: "--screenlearn-test"), idx + 1 < CommandLine.arguments.count {
            let pasted = CommandLine.arguments[idx + 1]
            let only = CommandLine.arguments.first { $0.hasPrefix("only=") }.map { String($0.dropFirst(5)) }
            Task { @MainActor in
                if !CGPreflightScreenCaptureAccess() {
                    print("SCREENLEARN нет разрешения «Запись экрана» — запрашиваю")
                    _ = CGRequestScreenCaptureAccess()
                    exit(1)
                }
                try? await Task.sleep(nanoseconds: 3_000_000_000)
                guard let front = NSWorkspace.shared.frontmostApplication, front.bundleIdentifier == only else {
                    print("SCREENLEARN отменён: впереди \(NSWorkspace.shared.frontmostApplication?.bundleIdentifier ?? "?")")
                    exit(1)
                }
                let pairs = await ScreenLearner.findEdits(pasted: pasted, pid: front.processIdentifier)
                print("SCREENLEARN правки: \(pairs.map { "\($0.wrong) → \($0.right)" })")
                exit(0)
            }
            return
        }

        // Скрытый отладочный режим: `VoiceVoice --audit-dict` — печатает ревизию
        // словаря правок (то же, что кнопка «Ревизия…») и выходит.
        if CommandLine.arguments.contains("--audit-dict") {
            let entries = CorrectionStore.shared.allOrdered()
            let findings = DictionaryAudit.audit(entries)
            print("AUDIT: правил \(entries.count), с замечаниями \(findings.count)")
            for f in findings {
                print("  «\(f.entry.wrong)» → «\(f.entry.right)» — \(f.reason)"
                      + (f.neverUsed ? " · не применялось" : ""))
            }
            exit(0)
        }

        // Скрытый отладочный режим: `VoiceVoice --paste-test "текст" only=<bundle id> [moved]` —
        // через 4 с вставляет текст (как после диктовки) и печатает исход и содержимое
        // буфера. Вставляет ТОЛЬКО если активно указанное приложение — иначе текст ушёл бы
        // в то, чем пользователь занят в этот момент. `moved` — как будто был клик.
        if let idx = CommandLine.arguments.firstIndex(of: "--paste-test"),
           idx + 1 < CommandLine.arguments.count {
            let text = CommandLine.arguments[idx + 1]
            let moved = CommandLine.arguments.contains("moved")
            let only = CommandLine.arguments.first { $0.hasPrefix("only=") }.map { String($0.dropFirst(5)) }
            Task { @MainActor in
                try? await Task.sleep(nanoseconds: 4_000_000_000)
                let frontApp = NSWorkspace.shared.frontmostApplication
                guard let only, frontApp?.bundleIdentifier == only else {
                    print("PASTE-TEST отменён: активно \(frontApp?.bundleIdentifier ?? "?"), ожидалось \(only ?? "(не указано only=)")")
                    exit(1)
                }
                let front = frontApp?.localizedName ?? "?"
                let outcome = await TextInserter.shared.paste(text, focusMayHaveMoved: moved)
                try? await Task.sleep(nanoseconds: 800_000_000)
                let clip = NSPasteboard.general.string(forType: .string) ?? "(пусто)"
                print("PASTE-TEST front=\(front) outcome=\(outcome) clipboard=\(clip == text ? "НАШ ТЕКСТ" : "прежнее: " + String(clip.prefix(40)))")
                // Вставку не проверить — текст лежит в буфере 15 с, потом возвращается прежнее.
                if outcome == .pastedNoAutoLearn {
                    try? await Task.sleep(nanoseconds: 16_000_000_000)
                    let later = NSPasteboard.general.string(forType: .string) ?? "(пусто)"
                    print("PASTE-TEST через 16 с clipboard=\(later == text ? "НАШ ТЕКСТ" : "прежнее: " + String(later.prefix(40)))")
                }
                exit(0)
            }
            return
        }

        // Скрытый отладочный режим: `VoiceVoice --update-test [install]` — проверка
        // обновления без кликов по меню и без алертов (с `install` — полный цикл:
        // скачивание DMG + установка в /Applications, БЕЗ перезапуска). Текущую
        // версию можно подменить: VOICEVOICE_FAKE_VERSION=1.0.0.
        if let idx = CommandLine.arguments.firstIndex(of: "--update-test") {
            let doInstall = idx + 1 < CommandLine.arguments.count
                && CommandLine.arguments[idx + 1] == "install"
            Task { @MainActor in
                do {
                    let release = try await AppUpdater.fetchLatestRelease()
                    let remote = AppUpdater.stripV(release.tag_name)
                    let current = AppUpdater.shared.currentVersion
                    let newer = AppUpdater.isNewer(remote, than: current)
                    let dmg = release.assets.first(where: { $0.name == "VoiceVoice.dmg" })
                    print("UPDATE-TEST current=\(current) latest=\(remote) newer=\(newer) dmg=\(dmg?.browser_download_url ?? "НЕТ")")
                    if doInstall, newer, let dmg, let url = URL(string: dmg.browser_download_url) {
                        try await AppUpdater.shared.downloadAndInstall(dmgURL: url, expectedVersion: remote)
                        print("UPDATE-TEST INSTALLED \(remote) → /Applications (перезапуск пропущен)")
                    }
                    exit(0)
                } catch {
                    print("UPDATE-TEST FAILED: \(error.localizedDescription)")
                    exit(1)
                }
            }
            return
        }

        // Скрытый отладочный режим: `VoiceVoice --api-server` — поднимает только
        // локальный HTTP API (127.0.0.1:<PORT>) и прогревает активный движок без
        // хоткеев, микрофона и UI (удобно для сквозной проверки без конфликта с
        // уже запущенным VoiceVoice.app).
        if CommandLine.arguments.contains("--api-server") {
            _ = Database.shared
            AppController.shared.warmUpIfNeeded()
            LocalAPIServer.shared.start { result in
                switch result {
                case .success(let port):
                    print("LOCAL-API READY http://127.0.0.1:\(port)/v1/audio/transcriptions")
                    fflush(stdout)
                case .failure(let error):
                    print("LOCAL-API FAILED: \(error.localizedDescription)")
                    fflush(stdout)
                    exit(1)
                }
            }
            return
        }

        // Touch the database singleton early so migrations run.
        _ = Database.shared

        AppController.shared.bootstrap()

        if AppController.shared.onboardingNeeded {
            WindowOpener.openOnboarding()
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        LocalAPIServer.shared.stop()
    }
}
