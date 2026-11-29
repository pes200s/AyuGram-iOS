import Foundation
import SwiftSignalKit

private let yandexTranslateEndpoint = URL(string: "https://api.browser.yandex.com/instaserp/translate")!
private let yandexTranslateSession: URLSession = {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.httpCookieStorage = nil
    configuration.httpShouldSetCookies = false
    configuration.timeoutIntervalForRequest = 20
    configuration.timeoutIntervalForResource = 30
    return URLSession(configuration: configuration)
}()

/// Serializes requests to the unofficial Yandex web endpoint and keeps a pause
/// between requests. The endpoint is not a supported public API and may change.
private final class YandexTranslateRequestQueue {
    static let shared = YandexTranslateRequestQueue()

    private let queue = DispatchQueue(label: "com.ayugram.yandex-translate")
    private var pending: [(@escaping () -> Void) -> Void] = []
    private var isRunning = false

    func enqueue(_ operation: @escaping (@escaping () -> Void) -> Void) {
        self.queue.async {
            self.pending.append(operation)
            self.startNext()
        }
    }

    private func startNext() {
        guard !self.isRunning, !self.pending.isEmpty else {
            return
        }
        self.isRunning = true
        let operation = self.pending.removeFirst()
        operation {
            self.queue.asyncAfter(deadline: .now() + .milliseconds(750)) {
                self.isRunning = false
                self.startNext()
            }
        }
    }
}

private func yandexFormEncode(_ value: String) -> String {
    let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")
    return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? ""
}

private func yandexFormBody(text: String, targetLanguage: String) -> Data {
    let fields: [(String, String)] = [
        ("text", text),
        ("brandID", "int"),
        ("statLang", targetLanguage),
        ("targetLang", "auto"),
        ("locale", targetLanguage),
        ("clid", "2270494"),
        ("disable", "serp"),
        ("use_llm_srv", "0")
    ]
    let body = fields.map { yandexFormEncode($0.0) + "=" + yandexFormEncode($0.1) }.joined(separator: "&")
    return body.data(using: .utf8) ?? Data()
}

private func yandexTargetLanguage(_ language: String) -> String {
    var value = language
    if value.hasSuffix("-raw") {
        value = String(value.dropLast(4))
    }
    value = value.lowercased()

    switch value {
    case "zh", "zh-hans", "zh-hant":
        // The no-key web endpoint exposes only the generic "zh" code.
        return "zh"
    case "nb":
        return "no"
    case "pt-br", "pt-pt", "pt":
        return "pt"
    default:
        return value.components(separatedBy: "-")[0].components(separatedBy: "_")[0]
    }
}

private func yandexSplitText(_ text: String, maxLength: Int = 5000) -> [String] {
    var result: [String] = []
    var current = ""
    var currentLength = 0

    for character in text {
        let characterLength = String(character).utf16.count
        if currentLength > 0 && currentLength + characterLength > maxLength {
            result.append(current)
            current = ""
            currentLength = 0
        }
        current.append(character)
        currentLength += characterLength
    }

    if !current.isEmpty {
        result.append(current)
    }
    return result
}

private func yandexTranslateRequest(_ text: String, _ targetLanguage: String) -> Signal<String, TranslateFetchError> {
    return Signal { subscriber in
        let cancelled = Atomic<Bool>(value: false)
        let taskDisposable = MetaDisposable()

        YandexTranslateRequestQueue.shared.enqueue { finishQueueSlot in
            let queueSlotCompleted = Atomic<Bool>(value: false)
            let finishQueueSlotOnce: () -> Void = {
                if !queueSlotCompleted.swap(true) {
                    finishQueueSlotOnce()
                }
            }
            if cancelled.with({ $0 }) {
                finishQueueSlotOnce()
                return
            }

            var request = URLRequest(url: yandexTranslateEndpoint)
            request.httpMethod = "POST"
            request.httpBody = yandexFormBody(text: text, targetLanguage: targetLanguage)
            request.setValue("application/x-www-form-urlencoded; charset=UTF-8", forHTTPHeaderField: "Content-Type")
            request.setValue("application/json", forHTTPHeaderField: "Accept")
            request.setValue("Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/144.0.0.0 YaBrowser/26.3.0.0 Safari/537.36", forHTTPHeaderField: "User-Agent")

            let task = yandexTranslateSession.dataTask(with: request) { data, response, _ in
                defer {
                    finishQueueSlot()
                }

                if cancelled.with({ $0 }) {
                    return
                }

                guard let httpResponse = response as? HTTPURLResponse,
                      httpResponse.statusCode == 200,
                      let data = data,
                      let root = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]],
                      let first = root.first,
                      let translatedText = first["text"] as? String,
                      !translatedText.isEmpty else {
                    subscriber.putError(.network)
                    return
                }

                subscriber.putNext(translatedText)
                subscriber.putCompletion()
            }

            taskDisposable.set(ActionDisposable {
                task.cancel()
            })

            if cancelled.with({ $0 }) {
                finishQueueSlotOnce()
                return
            }
            task.resume()
        }

        return ActionDisposable {
            let _ = cancelled.swap(true)
            taskDisposable.dispose()
        }
    }
}

/// Translates text through the unofficial, keyless Yandex Browser web endpoint.
/// Long input is split into conservative 5000 UTF-16-unit chunks and requests
/// are serialized with a 750 ms pause to reduce the chance of rate limiting.
public func ytranslate(_ text: String, _ toLang: String) -> Signal<String, TranslateFetchError> {
    if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
        return .single(text)
    }

    let targetLanguage = yandexTargetLanguage(toLang)
    let chunks = yandexSplitText(text)
    let signals = chunks.map { chunk in
        yandexTranslateRequest(chunk, targetLanguage)
    }

    return combineLatest(signals)
    |> map { results in
        return results.joined()
    }
}
