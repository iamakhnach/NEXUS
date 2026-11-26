import Foundation

/// Встроенные документы, профили, профили параметров и шаблоны. Идентификаторы стабильны, чтобы профили ссылались на документы.
public enum AIChatSeed {
    static let epoch = Date(timeIntervalSince1970: 1_700_000_000)

    public static let documents: [AIDocument] = [
        AIDocument(id: "seed.doc.system", kind: "system", title: "Базовые правила ответа",
                   content: "Отвечай по существу и по-честному. Если данных не хватает или ты не уверен — скажи об этом прямо и не выдумывай факты, ссылки и цифры. Задавай уточняющий вопрос, если от ответа зависит результат.",
                   createdAt: epoch, updatedAt: epoch),
        AIDocument(id: "seed.doc.programming", kind: "programming", title: "Правила программирования",
                   content: "- Показывай рабочий код, а не наброски; указывай язык в блоках кода.\n- Сначала кратко объясни решение, затем дай код, затем отметь допущения и ограничения.\n- Не придумывай несуществующие функции и параметры библиотек: если не уверен в API, так и скажи.\n- Учитывай обработку ошибок и граничные случаи.\n- Предлагай минимальное изменение, а не переписывание всего.",
                   createdAt: epoch, updatedAt: epoch),
        AIDocument(id: "seed.doc.architecture", kind: "architecture", title: "Архитектурные принципы",
                   content: "- Сравнивай варианты по критериям: сложность, расширяемость, стоимость поддержки, риски.\n- Явно называй компромиссы и условия, при которых выбор изменится.\n- Разделяй обязанности компонентов и описывай границы между ними.\n- Предлагай поэтапный путь миграции, если решение затрагивает существующий код.",
                   createdAt: epoch, updatedAt: epoch),
        AIDocument(id: "seed.doc.research", kind: "user", title: "Режим исследователя",
                   content: "- Разделяй установленные факты, мнения и твои предположения.\n- Структурируй ответ: вывод, аргументы, ограничения, что проверить дальше.\n- Если приводишь источники, ссылайся только на те, что есть в запросе; не приписывай источнику того, чего в нём нет.",
                   createdAt: epoch, updatedAt: epoch),
        AIDocument(id: "seed.doc.formatting", kind: "formatting", title: "Правила оформления ответов",
                   content: "Используй Markdown: заголовки для крупных разделов, списки для перечислений, таблицы для сравнений, блоки кода с указанием языка. Не перегружай ответ форматированием, если вопрос короткий.",
                   createdAt: epoch, updatedAt: epoch),
    ]

    public static let profiles: [AIBehaviorProfile] = [
        AIBehaviorProfile(id: "seed.profile.chat", name: "Обычный чат", builtin: true, summary: "Без дополнительных инструкций", documentIDs: []),
        AIBehaviorProfile(id: "seed.profile.coder", name: "Программист", builtin: true, summary: "Рабочий код, аккуратные допущения",
                          documentIDs: ["seed.doc.system", "seed.doc.programming", "seed.doc.formatting"], paramProfileID: "seed.params.precise"),
        AIBehaviorProfile(id: "seed.profile.architect", name: "Архитектор", builtin: true, summary: "Компромиссы и риски",
                          documentIDs: ["seed.doc.system", "seed.doc.architecture", "seed.doc.formatting"], paramProfileID: "seed.params.balanced"),
        AIBehaviorProfile(id: "seed.profile.researcher", name: "Исследователь", builtin: true, summary: "Факты отдельно от предположений",
                          documentIDs: ["seed.doc.system", "seed.doc.research"], paramProfileID: "seed.params.balanced"),
    ]

    public static let paramProfiles: [AIParamProfile] = [
        AIParamProfile(id: "seed.params.precise", name: "Точный", params: AIChatParams(temperature: 0.2, topP: 0.9), builtin: true),
        AIParamProfile(id: "seed.params.balanced", name: "Сбалансированный", params: AIChatParams(temperature: 0.7, topP: 0.95), builtin: true),
        AIParamProfile(id: "seed.params.creative", name: "Творческий", params: AIChatParams(temperature: 1.0, topP: 0.98), builtin: true),
    ]

    public static let templates: [AITemplate] = [
        AITemplate(id: "seed.tpl.explain", category: "Общие", title: "Объясни простыми словами", body: "Объясни простыми словами: {{тема}}"),
        AITemplate(id: "seed.tpl.review", category: "Код", title: "Ревью кода", body: "Проведи ревью кода на {{язык}}. Найди ошибки, риски и места для упрощения.\n\n{{код}}"),
        AITemplate(id: "seed.tpl.translate", category: "Текст", title: "Перевод", body: "Переведи на {{язык}}, сохранив стиль:\n\n{{текст}}"),
        AITemplate(id: "seed.tpl.summary", category: "Текст", title: "Краткое изложение", body: "Кратко изложи основное в {{число}} пунктах:\n\n{{текст}}"),
    ]
}
