/*
 * Модель чата: Gio.ListStore запечатанных айтемов для виртуального списка.
 * Айтемы строятся из событий SSE (см. handle_event) и из локальных действий UI.
 * Payload'ы v2 API экспериментальные — извлечение полей lenient,
 * сырой JSON айтемов инструментов сохраняется в details для отладки.
 */

// -------------------------------------------------------------------
// Типы айтемов
// -------------------------------------------------------------------

public class Iide.ChatItemBase : GLib.Object {
    // содержимое изменилось — ChatView пересобирает строку на месте;
    // модель по этому сигналу батчит только автоскролл (stream_refreshed)
    public signal void content_changed ();
}

// Пользовательское сообщение (правый «пузырёк»)
public class Iide.ChatUserItem : Iide.ChatItemBase {
    public string text { get; private set; default = ""; }
    // true — текст ввёл не iide (TUI/CLI/другое окно): в чате такой пузырёк
    // помечается подписью «из другого клиента»
    public bool external { get; private set; default = false; }
    // что прикреплено к сообщению (file:-вложение с диапазоном строк) — текстовая
    // подпись вида «src/foo.vala:120–180»; "" — вложений нет
    public string attach { get; private set; default = ""; }
    public ChatUserItem (string text, bool external = false, string attach = "") {
        this.text = text;
        this.external = external;
        this.attach = attach;
    }
}

// Карточка изменения файла из GET /api/session/{sid}/diff: путь от VCS-корня,
// статус, счётчики строк и сам unified diff
public class Iide.ChatDiffItem : Iide.ChatItemBase {
    public string file { get; set; default = ""; }       // путь относительно корня VCS
    public string abs_path { get; set; default = ""; }   // для «открыть в редакторе»
    public string patch { get; set; default = ""; }
    public string status { get; set; default = "modified"; }  // added|deleted|modified
    public int additions { get; set; default = 0; }
    public int deletions { get; set; default = 0; }
    public bool more { get; set; default = false; }      // сервер урезал патч
}

// Текст ассистента — стримится дельтами
public class Iide.ChatTextItem : ChatItemBase {
    public string text { get; set; default = ""; }

    public void append_delta (string delta) {
        text += delta;
        content_changed ();
    }
}

// Размышления модели — карточка в стиле TUI opencode: сворачиваемая,
// заголовок Thinking… (идёт) / Thought for Ns (завершена, по умолчанию цитата)
public class Iide.ChatReasoningItem : ChatItemBase {
    public string text { get; set; default = ""; }
    public bool running { get; set; default = true; }
    public int64 duration_ms { get; set; default = 0; }

    public void append_delta (string delta) {
        text += delta;
        content_changed ();
    }
}

// Айтем вызова инструмента: заголовок + состояние + сворачиваемые детали
public class Iide.ChatToolItem : Iide.ChatItemBase {
    public string call_id { get; set; default = ""; }
    public string title { get; set; default = ""; }
    public string state { get; set; default = "running"; } // running | success | error
    public string input_text { get; set; default = ""; }   // аргументы (decoded, не JSON-сырьё)
    public string output_text { get; set; default = ""; }  // результат (content[] текстом)
    public string message { get; set; default = ""; }      // сообщение ошибки
    public string details { get; set; default = ""; }      // сырой JSON для отладки
    // файл, к которому относится вызов (из аргументов/метаданных tool'а) —
    // по нему работает клик «открыть в редакторе»; "" — файл не опознан
    public string file_path { get; set; default = ""; }
    // патч вызова из metadata.files[].patch (edit/write/apply_patch): приходит
    // в live-кадре session.tool.success и в истории как часть state.metadata
    public string diff_text { get; set; default = ""; }
    public int diff_add { get; set; default = 0; }
    public int diff_del { get; set; default = 0; }
    // сервер пометил, что патч урезан (metadata.truncated)
    public bool diff_more { get; set; default = false; }

    public void update (string? state, string? details) {
        if (state != null && state != "") {
            this.state = state;
        }
        if (details != null) {
            this.details = details;
        }
        content_changed ();
    }
}

// Запрос разрешения (permission.asked): кнопки once/always/reject
public class Iide.ChatPermissionItem : Iide.ChatItemBase {
    public string request_id { get; set; default = ""; }
    public string action { get; set; default = ""; }
    public string resources { get; set; default = ""; } // список — через запятую
    public string message { get; set; default = ""; }
    public string state { get; set; default = "pending"; } // pending | sent | failed

    public void set_reply (string state) {
        this.state = state;
        content_changed ();
    }
}

// Форма-опрос (form.created) — так v2 отдаёт вопросы инструмента question:
// поля с вариантами ответа, у string-поля custom=true разрешает свой вариант.
// pending → sent → answered|cancelled; выбранные значения живут здесь, чтобы
// пересборка строки в ChatView их не теряла
public class Iide.ChatFormItem : Iide.ChatItemBase {
    public string fid { get; private set; default = ""; }
    public string title { get; private set; default = ""; }
    public OpenCodeFormInfo form { get; private set; }
    public string state { get; private set; default = "pending"; }
    public string answer_summary { get; private set; default = ""; }

    private Gee.HashMap<string, Gee.ArrayList<string>> picked;
    private Gee.HashMap<string, string> custom_text;

    public ChatFormItem (OpenCodeFormInfo form) {
        this.form = form;
        this.fid = form.fid;
        this.title = form.title != "" ? form.title : _("Вопрос");
        this.picked = new Gee.HashMap<string, Gee.ArrayList<string>> ();
        this.custom_text = new Gee.HashMap<string, string> ();
    }

    public Gee.ArrayList<string> values_of (string key) {
        if (!picked.has_key (key)) {
            picked[key] = new Gee.ArrayList<string> ();
        }
        return picked[key];
    }

    public bool is_picked (string key, string value) {
        return values_of (key).contains (value);
    }

    public string get_custom (string key) {
        return custom_text.has_key (key) ? custom_text[key] : "";
    }

    // текст своего варианта: без content_changed — иначе поле ввода
    // пересоберётся прямо во время ввода и потеряет фокус/незавершённый ввод;
    // чувствительность кнопки отправки пересчитывает сам ChatView
    public void set_custom (string key, string text) {
        custom_text[key] = text;
    }

    // multiselect — переключение, остальные поля — одиночный выбор
    public void pick (OpenCodeFormField f, string value) {
        var list = values_of (f.key);
        bool multi = f.field_type == "multiselect";
        if (list.contains (value)) {
            if (multi) {
                list.remove (value);
            }
        } else {
            if (multi) {
                list.add (value);
            } else {
                list.clear ();
                list.add (value);
                if (get_custom (f.key) != "") {
                    custom_text[f.key] = "";
                }
            }
        }
        content_changed ();
    }

    public bool all_required_filled () {
        if (form.fields.is_empty) {
            return false;
        }
        foreach (var f in form.fields) {
            if (!f.required) {
                continue;
            }
            if (values_of (f.key).is_empty && get_custom (f.key) == "") {
                return false;
            }
        }
        return true;
    }

    // {"answer":{...}} по форме: Form.Value — строка/число/bool/массив строк
    public string answer_json () {
        var b = new Json.Builder ();
        b.begin_object ();
        foreach (var f in form.fields) {
            var list = values_of (f.key);
            var free = get_custom (f.key);
            b.set_member_name (f.key);
            switch (f.field_type) {
            case "multiselect":
                b.begin_array ();
                foreach (var v in list) {
                    b.add_string_value (v);
                }
                if (free != "") {
                    b.add_string_value (free);
                }
                b.end_array ();
                break;
            case "boolean":
                b.add_boolean_value (list.contains ("true"));
                break;
            case "number":
            case "integer":
                string raw = list.is_empty ? free : list[0];
                double dv = double.parse (raw);
                if (f.field_type == "integer") {
                    b.add_int_value ((int64) dv);
                } else {
                    b.add_double_value (dv);
                }
                break;
            default:
                b.add_string_value (list.is_empty ? free : list[0]);
                break;
            }
        }
        b.end_object ();
        var gen = new Json.Generator ();
        gen.root = b.get_root ();
        return gen.to_data (null);
    }

    // свёрнутый вид после ответа: «Выбор цвета: red — «Красный»»
    public string summary_of (Json.Object? answer) {
        var parts = new Gee.ArrayList<string> ();
        foreach (var f in form.fields) {
            var shown = new Gee.ArrayList<string> ();
            if (answer != null && answer.has_member (f.key)) {
                var node = answer.get_member (f.key);
                if (node.get_node_type () == Json.NodeType.ARRAY) {
                    foreach (var v in node.get_array ().get_elements ()) {
                        shown.add (value_to_text (v));
                    }
                } else {
                    shown.add (value_to_text (node));
                }
            } else {
                shown.@clear ();
                shown.@add_all (values_of (f.key));
                if (shown.is_empty && get_custom (f.key) != "") {
                    shown.add (get_custom (f.key));
                }
            }
            if (!shown.is_empty) {
                var label = f.title != "" ? f.title : f.key;
                parts.add (label + ": " + string.joinv (", ", shown.to_array ()));
            }
        }
        return string.joinv ("; ", parts.to_array ());
    }

    private static string value_to_text (Json.Node n) {
        var vt = n.get_value_type ();
        if (vt == typeof (int64)) {
            return "%lld".printf (n.get_value ().get_int64 ());
        }
        if (vt == typeof (double)) {
            return "%.6g".printf (n.get_double ());
        }
        if (vt == typeof (bool)) {
            return n.get_boolean () ? _("да") : _("нет");
        }
        if (vt == typeof (string)) {
            return n.get_string ();
        }
        return "";
    }

    public void mark (string new_state, string? summary) {
        this.state = new_state;
        if (summary != null) {
            this.answer_summary = summary;
        }
        content_changed ();
    }
}

// Служебная строка статуса выполнения
public class Iide.ChatStatusItem : Iide.ChatItemBase {
    public string label { get; set; default = ""; }
    public ChatStatusItem (string label) { this.label = label; }

    public void update_label (string label) {
        this.label = label;
        content_changed ();
    }
}

// Итоги по расходлам за прогон
public class Iide.ChatUsageItem : Iide.ChatItemBase {
    public double cost { get; set; default = 0.0; }
    public int64 tokens_input { get; set; default = 0; }
    public int64 tokens_output { get; set; default = 0; }
    public int64 tokens_reasoning { get; set; default = 0; }

    public string formatted () {
        return _("Токены: %lld в / %lld из / %lld размышл · стоимость $%.4f")
            .printf (tokens_input, tokens_output, tokens_reasoning, cost);
    }
}

// -------------------------------------------------------------------
// Модель
// -------------------------------------------------------------------

public class Iide.OpenCodeChatModel : GLib.Object {
    private const string LOG_DOMAIN = "OPENCODE-CHAT";

    public GLib.ListStore items { get; private set; }

    // Ответы на permission-запросы из UI (кнопки в ChatView) — сервис-слой
    // транслирует их в REST
    public signal void permission_reply_requested (string request_id, string decision);
    // ответы на форму-опрос из UI (кнопки в ChatView) — сервис-слой в REST
    public signal void form_reply_requested (string form_id, string answer_json);
    public signal void form_cancel_requested (string form_id);

    // Пакетное «во время стриминга что-то изменилось» — нужен только для
    // автоскролла; сами строки ChatView пересобирает по content_changed айтема
    // (GtkListView на items_changed по позиции bind не перевыпускает — отказались)
    public signal void stream_refreshed ();

    // список заменён целиком (смена сессии/replay, «новая сессия») — вьюха
    // принудительно прокручивает в конец и включает follow_bottom
    public signal void history_replaced ();

    private weak WindowSession session;
    private weak LoggerService logger;

    private string session_id = "";
    private weak ChatTextItem? current_text = null;
    private weak ChatReasoningItem? current_reasoning = null;
    private int64 reasoning_started_us = 0;
    private weak ChatStatusItem? current_status = null;
    private weak ChatUsageItem? current_usage = null;

    private Gee.HashMap<string, ChatToolItem> tool_items;
    // показанные user-сообщения сессии по id: свои промпты регистрируются ДО
    // отправки (id генерируется клиентом), серверное эхо session.inbox.enqueued
    // с тем же inboxID пропускается, внешние (TUI/CLI) — добавляются
    private Gee.HashSet<string> user_msg_ids;
    // id последнего показанного user-сообщения (своего или внешнего) — нужно
    // как «от» для GET /api/session/{sid}/diff: сервер диффит ход этого сообщения
    public string last_user_msg_id { get; private set; default = ""; }
    // части ответа адресуются парой (assistantMessageID, ordinal): ключ →
    // айтем, которому сейчас принадлежат дельты этой части
    private Gee.HashMap<string, ChatTextItem> text_parts;
    private Gee.HashMap<string, ChatReasoningItem> reasoning_parts;
    // ключи частей, открытых на момент доставки steer-сообщения: следующая
    // дельта такой части продолжает её НОВЫМ айтемом ниже пузырька
    private Gee.HashSet<string> split_parts;
    // пузырьки, добавленные до доставки (свои при send_prompt, внешние при
    // inbox.enqueued): id сообщения → айтем; на inbox.delivered пузырёк
    // переставляется на границу шага — там сообщение увиделась модель
    private Gee.HashMap<string, ChatUserItem> pending_bubbles;
    // идёт ли исполнение (нужно, чтобы отличать steer от обычного send)
    private bool exec_running = false;
    // идем ли историю (replay) — восстановленные пузырьки не должны участвовать
    // в перестановке steer-границы
    private bool replaying = false;
    private string current_text_key = "";
    private string current_reasoning_key = "";
    // хвост незакрытой части, подхваченный из истории при входе в сессию с идущим
    // обменом: живые дельты обязаны попасть в ТОТ ЖЕ блок, иначе ответ рвётся пополам
    private ChatTextItem? tail_text = null;
    private string tail_text_msg = "";
    private ChatReasoningItem? tail_reasoning = null;
    private string tail_reasoning_msg = "";
    // сообщение, по которому обмен не закрыт и подхвачен из истории (пусто, если
    // такого нет или его уже закрыли) — нужно сервису, чтобы дорисовать финал,
    // если событие окончания прошло мимо (мы ещё не смотрели эту сессию)
    private string inflight_msg = "";
    private uint refresh_source_id = 0;

    public OpenCodeChatModel (WindowSession session) {
        this.session = session;
        this.logger = session.logger_service;
        this.items = new GLib.ListStore (typeof (ChatItemBase));
        this.tool_items = new Gee.HashMap<string, ChatToolItem> ();
        this.user_msg_ids = new Gee.HashSet<string> ();
        this.text_parts = new Gee.HashMap<string, ChatTextItem> ();
        this.reasoning_parts = new Gee.HashMap<string, ChatReasoningItem> ();
        this.split_parts = new Gee.HashSet<string> ();
        this.pending_bubbles = new Gee.HashMap<string, ChatUserItem> ();
    }

    public void attach_session (string sid) {
        session_id = sid;
    }

    // Полный сброс чата. ВАЖНО: session_id здесь не трогается — replay() вызывает
    // именно этот сброс, а сессию к чату привязывает вызывающий код (switch_session)
    private void reset_chat_state () {
        items.remove_all ();
        tool_items.clear ();
        user_msg_ids.clear ();
        last_user_msg_id = "";
        text_parts.clear ();
        reasoning_parts.clear ();
        split_parts.clear ();
        pending_bubbles.clear ();
        exec_running = false;
        current_text_key = "";
        current_reasoning_key = "";
        current_text = null;
        current_reasoning = null;
        current_status = null;
        current_usage = null;
        tail_text = null;
        tail_text_msg = "";
        tail_reasoning = null;
        tail_reasoning_msg = "";
        inflight_msg = "";
    }

    // «Новый диалог»: чат пустой и своей сессии ещё нет. session_id обязан
    // обнулиться — иначе (как было) фильтр ниже продолжал пропускать события
    // прежней сессии, и пока S1 исполнялась, её текст/_reasoning_ и карточки
    // дорисовывались в пустом чате новой сессии
    public void new_conversation () {
        reset_chat_state ();
        session_id = "";
    }

    public void add_user_message (string text, string? msg_id = null, string attach = "") {
        if (msg_id != null && msg_id != "") {
            user_msg_ids.add (msg_id);
            last_user_msg_id = msg_id;
        }
        var bubble = new ChatUserItem (text, false, attach);
        add_item (bubble);
        // steer: сообщение отправлено посреди исполнения — модель увидит его
        // только на границе шага, туда пузырёк и переедет на inbox.delivered
        if (exec_running && !replaying && msg_id != null && msg_id != "") {
            pending_bubbles[msg_id] = bubble;
        }
    }

    // session.inbox.enqueued: item.type == "user", text в item.payload.text.
    // Своё эхо (inboxID уже зарегистрирован) пропускаем, внешнее (TUI/CLI) —
    // показываем тем же пузырьком; повтор с тем же inboxID тоже исключаем
    private void add_inbox_user_message (Json.Object? data) {
        if (data == null) {
            return;
        }
        string inbox_id = str_member (data, { "inboxID" }) ?? "";
        var item = obj_member (data, "item");
        if (item == null || str_member (item, { "type" }) != "user") {
            return;
        }
        var payload = obj_member (item, "payload");
        string text = str_member (payload, { "text" }) ?? "";
        if (inbox_id != "" && user_msg_ids.contains (inbox_id)) {
            logger.debug (LOG_DOMAIN, "Эхо своего промпта пропущено: %s".printf (inbox_id));
            return;
        }
        if (inbox_id != "") {
            user_msg_ids.add (inbox_id);
            last_user_msg_id = inbox_id;
        }
        if (text != "") {
            // внешнее сообщение (TUI/CLI/другое окно iide) — пузырёк с пометкой
            var bubble = new ChatUserItem (text, true);
            add_item (bubble);
            logger.debug (LOG_DOMAIN, "Внешнее сообщение из inbox: %s (%s)".printf(
                inbox_id, text.length > 60 ? text[:60] + "…" : text));
            if (exec_running && inbox_id != "") {
                pending_bubbles[inbox_id] = bubble;
            }
        }
    }

    // Заполнение списка разложенной историей из REST (см. OpenCodeClient.list_messages)
    public void replay (Gee.ArrayList<OpenCodeHistoryPart> parts) {
        reset_chat_state ();
        replaying = true;
        // сообщение, обмен по которому сервер ещё не закрыл (часть с in_flight) —
        // по нему потом закрываем залипший спиннер, если окончание пришло мимо
        string inflight_mid = "";
        foreach (var p in parts) {
            if (p.in_flight) {
                inflight_mid = p.msg_id;
            }
            switch (p.role) {
            case "user":
                // attach из истории — та же подпись «📎 foo.vala:10-12», что и при
                // живой отправке (без неё после перезагрузки проекта вложения у
                // своих сообщений выглядели бы потерянными)
                add_user_message (p.text, p.msg_id, p.attach);
                break;
            case "tool":
                var tool = new ChatToolItem ();
                tool.title = p.title != "" ? p.title : _("Инструмент");
                tool.state = p.state != "" ? p.state : "unknown";
                tool.input_text = p.input_text;
                tool.output_text = p.output_text;
                tool.details = p.details;
                resolve_tool_file (tool, p.details);
                add_item (tool);
                // вызов ещё не завершён (замер: state=running, time без completed) —
                // регистрируем карточку по callID, чтобы живые события того же
                // вызова обновили её, а не создали вторую
                if (p.in_flight && p.call_id != "") {
                    tool.call_id = p.call_id;
                    tool_items.set (p.call_id, tool);
                    logger.debug (LOG_DOMAIN, "Replay: незакрытый вызов %s подхвачен карточкой"
                        .printf (p.call_id));
                }
                break;
            case "open":
                // метка «обмен по сообщению ещё не закрыт, частей в истории нет» —
                // в чате не отображается, но по ней ставится спиннер и заметка
                break;
            case "compaction":
                // исторический след компакции — иначе вслепую не узнать,
                // была ли она в сессии
                var why = p.title == "auto" ? _("автоматически")
                          : (p.title == "manual" ? _("вручную") : "");
                add_note (("🗜 " + _("Здесь сервер сжал контекст%s (до: ~%lld токенов)")).printf (
                    why != "" ? " (" + why + ")" : "", p.tok_input + p.tok_cache_read));
                break;
            default:
                if (p.is_reasoning) {
                    if (p.text.strip () == "" && !p.in_flight) {
                        // пустая reasoning-часть в истории — частый случай: сервер
                        // дописывает её текст только по закрытии части (замер mid-run:
                        // 0 символов при 569 дельтах). Пустая закрытая карточка
                        // «Thinking» ничего не показывает, поэтому её не заводим.
                        // Незакрытую пустую оставляем: это текущее размышление, его
                        // хвост подхватят живые дельты (adopt_inflight_reasoning)
                        break;
                    }
                    var r = new ChatReasoningItem ();
                    r.running = false;
                    r.text = p.text;
                    if (p.time_end > p.time_start) {
                        r.duration_ms = p.time_end - p.time_start;
                    }
                    add_item (r);
                    if (p.in_flight) {
                        adopt_inflight_reasoning (r, p);
                    }
                    break;
                }
                var item = new ChatTextItem ();
                item.text = p.text;
                add_item (item);
                if (p.in_flight) {
                    adopt_inflight_text (item, p);
                }
                break;
            }
        }
        if (inflight_mid != "") {
            // обмен по последнему сообщению ещё не закрыт: чат обязан выглядеть как
            // живой — занятость для steer-пузырьков, спиннер «Выполняется…» и
            // честная заметка о том, что часть размышлений восстановить нельзя
            exec_running = true;
            inflight_msg = inflight_mid;
            add_note (_("⏳ В сессии идёт обмен: показан ответ, уже сохранённый сервером. Размышления текущей части сервер дописывает только по её закрытии, поэтому до момента входа они не видны."));
            var status = new ChatStatusItem (_("Выполняется…"));
            current_status = status;
            add_item (status);
            logger.info (LOG_DOMAIN, "Replay: обмен не закрыт (%s), хвост подхвачен (text=%s reasoning=%s)".printf(
                inflight_mid,
                tail_text != null ? tail_text_msg : "-", tail_reasoning != null ? tail_reasoning_msg : "-"));
        }
        logger.info (LOG_DOMAIN, "История подгружена: частей %d, сессия %s".printf (parts.size, session_id));
        replaying = false;
        history_replaced ();
    }

    // Вход в сессию с незакрытым сообщением: хвост истории становится целью живых
    // дельт. Живой ключ части — пара (assistantMessageID, ordinal); в истории
    // ordinal у частей НЕ отдаётся (ключи part: text/type и native/text/time/type),
    // но по замеру всего живого захвата у ассистентского сообщения не бывает больше
    // одной текстовой и одной размышительной части и обе идут с ordinal 0
    // (803 reasoning + 117 text стартов, сообщений с >1 частью одного вида — 0).
    // Значит ключ восстанавливается однозначно: "<msgID>:0".
    private void adopt_inflight_text (ChatTextItem item, OpenCodeHistoryPart p) {
        tail_text = item;
        tail_text_msg = p.msg_id;
        if (p.msg_id != "") {
            text_parts[p.msg_id + ":0"] = item;
        }
        current_text = item;
        current_text_key = p.msg_id != "" ? p.msg_id + ":0" : "";
    }

    private void adopt_inflight_reasoning (ChatReasoningItem item, OpenCodeHistoryPart p) {
        tail_reasoning = item;
        tail_reasoning_msg = p.msg_id;
        // часть пишется прямо сейчас — иначе карточка размышлений закроется раньше
        // времени и потеряет спиннер
        item.running = true;
        if (p.msg_id != "") {
            reasoning_parts[p.msg_id + ":0"] = item;
        }
        current_reasoning = item;
        current_reasoning_key = p.msg_id != "" ? p.msg_id + ":0" : "";
        // длительность считаем от начала части, а не от момента входа в сессию
        if (p.time_start > 0) {
            int64 elapsed_us = (GLib.get_real_time () / 1000 - p.time_start) * 1000;
            if (elapsed_us > 0) {
                reasoning_started_us = GLib.get_monotonic_time () - elapsed_us;
            }
        }
    }

    public string get_inflight_msg () {
        return inflight_msg;
    }

    // Сервис перепроверил историю и сказал, что обмен по подхваченному сообщению
    // уже закрыт, а мы его окончания не увидели (событие пришло, когда сессию
    // ещё не смотрели) — дорисовываем финал, иначе спиннер залипнет
    public void settle_finished_inflight () {
        if (inflight_msg == "") {
            return;
        }
        logger.info (LOG_DOMAIN, "Replay: обмен %s уже закрыт сервером, спиннер закрыт".printf(
            inflight_msg));
        inflight_msg = "";
        exec_running = false;
        pending_bubbles.clear ();
        split_parts.clear ();
        close_open_items ();
        finish_status (_("Готово"));
    }

    public void add_note (string text) {
        add_item (new ChatStatusItem (text));
    }

    private void add_item (ChatItemBase item) {
        item.content_changed.connect (() => { schedule_refresh (item); });
        items.append (item);
    }

    // -------------------------------------------------------------------
    // Переработка событий SSE в айтемы списка
    // -------------------------------------------------------------------

    public void handle_event (string type, Json.Object? data, string raw_source) {
        // Фильтр событий чужих сессий — строгий. Замер по 88 777 живым кадрам
        // общего сервиса: sessionID есть на верхнем уровне у всех нужных типов,
        // КРОМЕ form.created — там он вложен в data.form. Прежняя наивная сверка
        // по data.sessionID давала null для form.created, карточка проходила фильтр,
        // и опросы из чужих сессий (моё агентское исполнение, TUI, окно другого
        // проекта) приезжали в чат просматриваемой сессии.
        // Пустой session_id («новый диалог», своя сессия ещё не создана) — тоже
        // повод отбросить: иначе хвост прежней сессии дорисовывался в пустом чате.
        string? sid = OpenCodeClient.event_sid (data);
        if (sid == null || session_id == "" || sid != session_id) {
            if (sid != null && (type.has_prefix ("form.") || type.has_prefix ("permission."))) {
                logger.debug (LOG_DOMAIN, "Карточка %s из чужой сессии %s отброшена (у нас %s)".printf (
                    type, sid, session_id != "" ? session_id : "нет сессии"));
            }
            return;
        }

        switch (type) {
        case "session.execution.started":
            if (inflight_msg != "") {
                // мы вошли в середину обмена, а окончание прежнего шага пришло мимо
                // (сессию ещё не смотрели): новый started означает, что прежний шаг
                // уже закрыт — иначе спиннер «Выполняется…» остался бы навсегда
                finish_status (_("Готово"));
                logger.info (LOG_DOMAIN, "Replay: прежний обмен %s закрыт стартом нового шага"
                    .printf (inflight_msg));
                inflight_msg = "";
            }
            exec_running = true;
            close_open_items ();
            current_text = null;
            current_reasoning = null;
            current_text_key = "";
            current_reasoning_key = "";
            current_usage = null;
            var status = new ChatStatusItem (_("Выполняется…"));
            current_status = status;
            add_item (status);
            break;
        case "session.execution.succeeded":
            exec_running = false;
            inflight_msg = "";
            pending_bubbles.clear ();
            split_parts.clear ();
            close_open_items ();
            finish_status (_("Готово"));
            break;
        case "session.execution.failed":
            exec_running = false;
            inflight_msg = "";
            pending_bubbles.clear ();
            split_parts.clear ();
            close_open_items ();
            finish_status (_("Ошибка"));
            break;
        case "session.execution.interrupted":
            exec_running = false;
            inflight_msg = "";
            pending_bubbles.clear ();
            split_parts.clear ();
            close_open_items ();
            finish_status (_("Прервано"));
            break;
        case "session.inbox.enqueued":
            add_inbox_user_message (data);
            break;
        case "session.inbox.delivered":
            settle_bubble (str_member (data, { "inboxID" }) ?? "");
            break;
        case "session.text.started": {
            // если под этой же ключевой парой уже стоит блок из истории (вход в
            // середину обмена), повторный started не плодит второй блок — живой
            // текст продолжает тот же блок
            string sk = part_key (data);
            var assistant = (sk != "") ? text_parts.get (sk) : null;
            if (assistant == null) {
                assistant = new ChatTextItem ();
                add_item (assistant);
            } else {
                logger.debug (LOG_DOMAIN, "Склейка: started части %s принят тем же блоком истории".printf (sk));
            }
            current_text = assistant;
            current_text_key = sk;
            if (current_text_key != "") {
                text_parts[current_text_key] = assistant;
            }
            break;
        }
        case "session.text.delta":
            append_text_delta (data);
            break;
        case "session.text.ended": {
            string tk = part_key (data);
            if (tk != "") {
                text_parts.unset (tk);
                split_parts.remove (tk);
                if (tk == current_text_key) {
                    current_text = null;
                    current_text_key = "";
                }
            } else {
                current_text = null;
            }
            break;
        }
        case "session.reasoning.started": {
            string sk = part_key (data);
            var reasoning = (sk != "") ? reasoning_parts.get (sk) : null;
            if (reasoning == null) {
                reasoning = new ChatReasoningItem ();
                add_item (reasoning);
                reasoning_started_us = GLib.get_monotonic_time ();
            } else {
                reasoning.running = true;
                logger.debug (LOG_DOMAIN, "Склейка: started части размышлений %s принят той же карточкой".printf (sk));
            }
            current_reasoning = reasoning;
            current_reasoning_key = sk;
            if (current_reasoning_key != "") {
                reasoning_parts[current_reasoning_key] = reasoning;
            }
            break;
        }
        case "session.reasoning.delta":
            append_reasoning_delta (data);
            break;
        case "session.reasoning.ended": {
            string rk = part_key (data);
            var it = rk != "" ? reasoning_parts.get (rk) : current_reasoning;
            if (it == null) {
                it = current_reasoning;
            }
            if (it != null && it.running) {
                it.running = false;
                if (it.duration_ms == 0 && reasoning_started_us > 0) {
                    it.duration_ms = (GLib.get_monotonic_time () - reasoning_started_us) / 1000;
                }
                it.content_changed ();
            }
            if (rk != "") {
                reasoning_parts.unset (rk);
                split_parts.remove (rk);
                if (rk == current_reasoning_key) {
                    current_reasoning = null;
                    current_reasoning_key = "";
                }
            } else {
                current_reasoning = null;
            }
            reasoning_started_us = 0;
            break;
        }
        case "session.tool.input.started":
        case "session.tool.called":
        case "session.tool.progress":
            upsert_tool (data, raw_source, "running");
            break;
        case "session.tool.input.ended": {
            var item = upsert_tool (data, raw_source, "running");
            if (item != null) {
                var input_full = str_member (data, { "text" });
                if (input_full != null && input_full != "") {
                    item.input_text = OpenCodeClient.format_input_string (input_full);
                    // полные аргументы (JSON одной строкой) — здесь опознаём файл
                    resolve_tool_file (item, raw_source);
                    extract_tool_diff (item, raw_source);
                    item.content_changed ();
                }
            }
            break;
        }
        case "session.tool.input.delta": {
            var call_id = str_member (data, { "id" });
            var item = call_id != null ? tool_items.get (call_id) : null;
            var delta = str_member (data, { "delta" });
            if (item != null && delta != null) {
                item.input_text += delta;
                item.content_changed ();
            }
            break;
        }
        case "session.tool.success":
            upsert_tool (data, raw_source, "success");
            break;
        case "session.tool.failed":
            upsert_tool (data, raw_source, "error");
            break;
        case "permission.asked":
            add_permission_from_event (data);
            break;
        case "form.created":
            add_form_from_event (data);
            break;
        case "form.replied":
            mark_form_settled (data, "answered");
            break;
        case "form.cancelled":
            mark_form_settled (data, "cancelled");
            break;
        case "session.usage.updated":
            update_usage (data);
            break;
        case "session.compaction.delta":
            // стриминг текста свода при компакции — своих карточек не делаем,
            // service показывает компакцию заметками; не плодим и пачку debug-строк
            break;
        default:
            logger.debug (LOG_DOMAIN, "Событие: " + type + " " + raw_source);
            break;
        }
    }

    // -------------------------------------------------------------------
    // Вспомогательные разборщики
    // -------------------------------------------------------------------

    private string? str_member (Json.Object? obj, string[] keys) {
        if (obj == null) {
            return null;
        }
        foreach (var key in keys) {
            if (!obj.has_member (key)) {
                continue;
            }
            var node = obj.get_member (key);
            if (node != null && node.get_value_type () == typeof (string)) {
                return node.get_string ();
            }
        }
        return null;
    }

    private Json.Object? obj_member (Json.Object? obj, string key) {
        if (obj == null || !obj.has_member (key)) {
            return null;
        }
        var node = obj.get_member (key);
        return (node != null && node.get_node_type () == Json.NodeType.OBJECT)
               ? node.get_object () : null;
    }

    private string str_list_member (Json.Object? obj, string key) {
        if (obj == null || !obj.has_member (key)) {
            return "";
        }
        var node = obj.get_member (key);
        if (node == null || node.get_node_type () != Json.NodeType.ARRAY) {
            return "";
        }
        var parts = new Gee.ArrayList<string> ();
        foreach (var el in node.get_array ().get_elements ()) {
            if (el.get_value_type () == typeof (string)) {
                parts.add (el.get_string ());
            }
        }
        return string.joinv (", ", parts.to_array ());
    }

    private void finish_status (string label) {
        var status = current_status;
        current_status = null;
        if (status != null) {
            uint pos;
            if (items.find (status, out pos)) {
                status.update_label (label);
            }
        }
    }

    // терминал исполнения (старт/финиш/прерывание): если reasoning.ended
    // не пришёл (обрыв посреди размышления), сворачиваем незакрытую
    // Thinking-карточку — иначе спиннер «Thinking…» крутится вечно
    private void close_open_items () {
        if (current_reasoning != null && current_reasoning.running) {
            current_reasoning.running = false;
            if (reasoning_started_us > 0) {
                current_reasoning.duration_ms =
                    (GLib.get_monotonic_time () - reasoning_started_us) / 1000;
            }
            current_reasoning.content_changed ();
        }
        // подхваченный из истории хвост больше не нужен: на старте/конце обмена
        // он либо уже закрыт событием .ended, либо вообще не относился к живому шагу
        tail_text = null;
        tail_text_msg = "";
        tail_reasoning = null;
        tail_reasoning_msg = "";
    }

    // дельта размышлений — в айтем своей части (assistantMessageID:ordinal),
    // создаёт, если started потеряли или часть уже разрезана границей доставки
    private void append_reasoning_delta (Json.Object? data) {
        var delta = str_member (data, { "text", "delta", "content" });
        if (delta == null) {
            return;
        }
        string key = part_key (data);
        ChatReasoningItem? item = null;
        if (key != "") {
            if (split_parts.contains (key)) {
                item = new ChatReasoningItem ();
                reasoning_parts[key] = item;
                add_item (item);
                reasoning_started_us = GLib.get_monotonic_time ();
                split_parts.remove (key);
                logger.debug (LOG_DOMAIN, "Steer: часть размышлений %s продолжается ниже пузырька".printf (key));
            } else {
                item = reasoning_parts.get (key);
            }
        }
        if (item == null) {
            item = current_reasoning;
            if (item == null) {
                item = new ChatReasoningItem ();
                add_item (item);
                reasoning_started_us = GLib.get_monotonic_time ();
            }
        }
        current_reasoning = item;
        current_reasoning_key = key;
        item.append_delta (delta);
    }

    // дельта текста ассистента — маршрутизируется по ключу части, чтобы
    // «разрезанная» границей доставки часть продолжалась новым айтемом
    private void append_text_delta (Json.Object? data) {
        var delta = str_member (data, { "text", "delta", "content" });
        if (delta == null) {
            return;
        }
        string key = part_key (data);
        ChatTextItem? item = null;
        if (key != "") {
            if (split_parts.contains (key)) {
                item = new ChatTextItem ();
                text_parts[key] = item;
                add_item (item);
                split_parts.remove (key);
                logger.debug (LOG_DOMAIN, "Steer: текстовая часть %s продолжается ниже пузырька".printf (key));
            } else {
                item = text_parts.get (key);
            }
        }
        if (item == null) {
            item = current_text;
            if (item == null) {
                item = new ChatTextItem ();
                add_item (item);
            }
        }
        current_text = item;
        current_text_key = key;
        item.append_delta (delta);
    }

    // ключ части ответа: (assistantMessageID, ordinal) — стабильный адрес
    // одной и той же текстовой/размышительной части в SSE-потоке
    private string part_key (Json.Object? data) {
        if (data == null || !data.has_member ("assistantMessageID")) {
            return "";
        }
        var n = data.get_member ("assistantMessageID");
        if (n.get_value_type () != typeof (string)) {
            return "";
        }
        string ord = "";
        if (data.has_member ("ordinal")) {
            var on = data.get_member ("ordinal");
            if (on.get_value_type () == typeof (int64)) {
                ord = on.get_int ().to_string ();
            } else if (on.get_value_type () == typeof (double)) {
                ord = ((int64) on.get_double ()).to_string ();
            }
        }
        return n.get_string () + ":" + ord;
    }

    // доставка steer-сообщения: открытые части закрываем, их продолжение
    // начнётся ниже пузырька новыми айтемами (дельты той же пары key'а)
    private void freeze_open_parts () {
        bool closed = false;
        if (current_text != null && current_text_key != "") {
            closed = true;
            split_parts.add (current_text_key);
            logger.debug (LOG_DOMAIN, "Steer: текстовая часть %s закрыта границей доставки"
                .printf (current_text_key));
            current_text = null;
        }
        if (current_reasoning != null && current_reasoning_key != "") {
            if (current_reasoning.running) {
                current_reasoning.running = false;
                if (reasoning_started_us > 0) {
                    current_reasoning.duration_ms =
                        (GLib.get_monotonic_time () - reasoning_started_us) / 1000;
                }
                current_reasoning.content_changed ();
            }
            closed = true;
            split_parts.add (current_reasoning_key);
            logger.debug (LOG_DOMAIN, "Steer: часть размышлений %s закрыта границей доставки"
                .printf (current_reasoning_key));
            current_reasoning = null;
            reasoning_started_us = 0;
        }
        if (!closed) {
            // на границе не было открытых частей (обычно доставка приходится на
            // конец шага) — резать нечего, новые части сами встанут ниже пузырька
            logger.debug (LOG_DOMAIN, "Steer: на границе доставки открытых частей нет");
        }
    }

    // --- M4: файл, к которому относится вызов инструмента ---
    // Источник — сырой кадр (details): у read/edit/write это input.path,
    // у apply_patch — metadata.files[].file (относительно корня проекта) или
    // заголовок патча «*** Update File: …». input_text для разбора непригоден —
    // он уже разложен в читаемый текст (а в стриминге это ещё и осколки JSON).
    // Разыменовываем только в открытии: строку не подсвечиваем (offset у read —
    // номер строки окна, у patched-вызовов его нет вовсе)
    private void resolve_tool_file (ChatToolItem item, string? raw_json) {
        if (item.file_path != "") {
            return;
        }
        if (raw_json == null || raw_json == "") {
            raw_json = item.details;
        }
        var obj = parse_json_object (raw_json);
        if (obj == null) {
            return;
        }
        var data = obj_member (obj, "data");
        var scope = data != null ? data : obj;
        Json.Object? input = obj_member (scope, "input");
        if (input == null) {
            var st = obj_member (scope, "state");
            if (st != null) {
                input = obj_member (st, "input");
            }
        }
        string? path = null;
        if (input != null) {
            path = str_member (input, { "path", "filePath", "filepath", "filename" });
        }
        if (path == null) {
            // apply_patch/patch: metadata.files[] — относительные пути проекта
            Json.Object? meta = obj_member (scope, "metadata");
            if (meta == null) {
                var st2 = obj_member (scope, "state");
                if (st2 != null) {
                    meta = obj_member (st2, "metadata");
                }
            }
            path = first_file_from_metadata (meta);
        }
        if (path == null || path == "") {
            path = path_from_patch_text (item.input_text);
        }
        if (path == null || path == "") {
            // live-стриминг аргументов: полный JSON приходит только в
            // input.ended как data.text (текстом) — разбираем его отдельно
            var args = parse_json_object (str_member (scope, { "text" }) ?? "");
            if (args != null) {
                path = str_member (args, { "path", "filePath", "filepath", "filename" });
            }
        }
        if (path == null || path == "") {
            return;
        }
        // ordinary file check inside: read иногда указывает на каталог, а
        // клик по каталогу дал бы ошибку загрузки в логе
        var abs = make_tool_absolute (path);
        if (abs == "") {
            return;
        }
        item.file_path = abs;
    }

    private Json.Object? parse_json_object (string raw) {
        var parser = new Json.Parser ();
        try {
            if (!parser.load_from_data (raw)) {
                return null;
            }
        } catch (Error e) {
            return null;
        }
        var node = parser.get_root ();
        if (node == null || node.get_node_type () != Json.NodeType.OBJECT) {
            return null;
        }
        return node.get_object ();
    }

    // metadata.files[] = [{file:"OPENCODE_PLAN.md", patch:"Index: …"}]
    private string? first_file_from_metadata (Json.Object? meta) {
        if (meta == null || !meta.has_member ("files")) {
            return null;
        }
        var node = meta.get_member ("files");
        if (node.get_node_type () != Json.NodeType.ARRAY) {
            return null;
        }
        foreach (var el in node.get_array ().get_elements ()) {
            if (el.get_node_type () != Json.NodeType.OBJECT) {
                continue;
            }
            var o = el.get_object ();
            var p = str_member (o, { "file", "path" });
            if (p != null && p != "") {
                return p;
            }
        }
        return null;
    }

    // заголовки патча apply_patch: «*** Update File: src/x.vala» (бывает и
    // *** Add/Delete File); old_string/new_string не содержат таких меток
    private string? path_from_patch_text (string text) {
        if (text == "" || !text.contains ("***")) {
            return null;
        }
        foreach (var raw_line in text.split ("\n")) {
            var line = raw_line.strip ();
            if (!line.has_prefix ("***")) {
                continue;
            }
            int idx = -1;
            foreach (var kw in new string[] { "Update File: ", "Add File: ",
                                             "Delete File: ", "Move File: " }) {
                idx = line.index_of (kw);
                if (idx >= 0) {
                    break;
                }
            }
            if (idx < 0) {
                continue;
            }
            var cand = line.substring (idx + 2).strip ();   // после «: » — путь
            if (cand != "" && cand != "/dev/null") {
                return cand;
            }
        }
        return null;
    }

    // патч вызова: metadata.files[] = [{file, patch}] — у live-кадров это
    // data.metadata (приходит на session.tool.success), у истории —
    // state.metadata. Счётчиков строк сервер не даёт — считаем по патчу
    private void extract_tool_diff (ChatToolItem item, string? raw_json) {
        if (raw_json == null || raw_json == "") {
            raw_json = item.details;
        }
        var obj = parse_json_object (raw_json);
        if (obj == null) {
            return;
        }
        var data = obj_member (obj, "data");
        var scope = data != null ? data : obj;
        Json.Object? meta = obj_member (scope, "metadata");
        if (meta == null) {
            var st = obj_member (scope, "state");
            if (st != null) {
                meta = obj_member (st, "metadata");
            }
        }
        if (meta == null || !meta.has_member ("files")) {
            return;
        }
        var node = meta.get_member ("files");
        if (node.get_node_type () != Json.NodeType.ARRAY) {
            return;
        }
        var patches = new Gee.ArrayList<string> ();
        foreach (var el in node.get_array ().get_elements ()) {
            if (el.get_node_type () != Json.NodeType.OBJECT) {
                continue;
            }
            var patch = str_member (el.get_object (), { "patch" });
            if (patch != null && patch != "") {
                patches.add (patch);
            }
        }
        if (patches.is_empty) {
            return;
        }
        var text = string.joinv ("\n", patches.to_array ());
        if (text.length <= item.diff_text.length) {
            // более короткий патч не перетирает уже показанный (бывает, что
            // success даёт урезанный вариант после полного progress)
            return;
        }
        item.diff_text = text;
        item.diff_add = count_patch_lines (text, "+");
        item.diff_del = count_patch_lines (text, "-");
        if (meta.has_member ("truncated")) {
            var t = meta.get_member ("truncated");
            item.diff_more = t.get_value_type () == typeof (bool) ? t.get_boolean () : false;
        }
    }

    private int count_patch_lines (string patch, string marker) {
        int n = 0;
        foreach (var line in patch.split ("\n")) {
            if (line.has_prefix (marker)) {
                // заголовки файлов (+++/---) в счёт не идут
                if (line.has_prefix (marker + marker + " ") || line.has_prefix (marker + marker + "/")) {
                    continue;
                }
                n++;
            }
        }
        return n;
    }

    // M4.2: diff-карточки из GET /api/session/{sid}/diff
    public void show_diff (Gee.ArrayList<OpenCodeDiffInfo> diffs, string title) {
        if (diffs.is_empty) {
            add_note (_("🗕 Пустой diff: файлов ноль. Причина — либо в ходе не правили файлы, либо каталог сессии не в git (diff считается по VCS)"));
            return;
        }
        add_note (title);
        foreach (var d in diffs) {
            var item = new ChatDiffItem ();
            item.file = d.file;
            item.patch = d.patch;
            item.status = d.status;
            item.additions = d.additions;
            item.deletions = d.deletions;
            item.more = d.more;
            item.abs_path = make_tool_absolute (d.file);
            add_item (item);
        }
        logger.info (LOG_DOMAIN, "Diff: показано файлов %d (сессия %s)".printf (diffs.size, session_id));
    }

    // путь из diff/метаданных (часто относительный VCS-корня) → абсолютный;
    // открывается только если это существующий обычный файл
    private string make_tool_absolute (string p) {
        string abs = p;
        if (!abs.has_prefix ("/")) {
            abs = GLib.Path.build_filename (session.get_project_root_path (), abs);
        }
        try {
            var info = GLib.File.new_for_path (abs).query_info ("standard::type",
                GLib.FileQueryInfoFlags.NONE, null);
            if (info == null || info.get_file_type () != GLib.FileType.REGULAR) {
                return "";
            }
        } catch (GLib.Error e) {
            return "";
        }
        return abs;
    }

    // открыть файл по пути из карточки (tool-call или diff)
    public void open_file_path (string path) {
        if (path == "") {
            return;
        }
        var file = GLib.File.new_for_path (path);
        if (!file.query_exists (null)) {
            logger.info (LOG_DOMAIN, "Файл больше недоступен: %s".printf (path));
            return;
        }
        logger.info (LOG_DOMAIN, "Открыт файл: %s".printf (path));
        session.document_manager.open_document (file, null);
    }

    // ответ на клик по кнопке «открыть» в карточке tool-call
    public void open_tool_file (ChatToolItem item) {
        open_file_path (item.file_path);
    }

    // пузырёк, добавленный в момент отправки, переезжает на границу шага —
    // туда, где сообщение действительно увидела модель: всё, что добавилось
    // после пузырька, относится к шагам ДО доставки, значит оно должно быть
    // выше, а пузырёк — последним из «увиденного»
    private void settle_bubble (string inbox_id) {
        if (inbox_id == "") {
            return;
        }
        ChatUserItem? bubble = pending_bubbles.get (inbox_id);
        if (bubble == null) {
            // нет в pending — либо пузырёк не регистрировался (в момент отправки
            // exec_running был ложен, т.е. доставка вне исполнения), либо он уже
            // устоялся на прошлой границе
            logger.debug (LOG_DOMAIN, "Steer: пузырька %s в pending нет — перенос не применяется"
                .printf (inbox_id));
            return;
        }
        pending_bubbles.unset (inbox_id);
        // bubble != null проверен выше
        ChatUserItem b = (ChatUserItem) bubble;
        uint pos;
        if (items.find (b, out pos) && pos != items.get_n_items () - 1) {
            logger.debug (LOG_DOMAIN, "Steer: пузырёк %s перенесён с %u на %u"
                .printf (inbox_id, pos, items.get_n_items () - 1));
            // разовое remove+insert (замена позиции) в этой сборке GTK bind не
            // перевыпускает — тот же pitfall, что и с items_changed(pos,1,1);
            // воспроизводим проверенный путь replay: снять весь список и
            // выставить заново в новом порядке
            var snapshot = new Gee.ArrayList<ChatItemBase> ();
            for (uint i = 0; i < items.get_n_items (); i++) {
                snapshot.add ((ChatItemBase) items.get_item (i));
            }
            snapshot.remove (b);
            items.remove_all ();
            foreach (var it in snapshot) {
                items.append (it);
            }
            items.append (b);
            history_replaced ();
        } else {
            // положительное подтверждение: пузырёк уже стоит последним — переносить
            // нечего, значит всё добавленное после доставки и так окажется ниже
            logger.debug (LOG_DOMAIN, "Steer: пузырёк %s уже последний (#%u), перенос не требуется"
                .printf (inbox_id, items.get_n_items () - 1));
        }
        freeze_open_parts ();
    }

    private ChatToolItem? upsert_tool (Json.Object? data, string raw_source, string state) {
        var call_id = str_member (data, { "id", "callID", "callId", "toolCallID" });
        if (call_id == null) {
            // без идентификатора не с чем связывать обновление — создаём одиночный айтем
            if (state == "running") {
                var orphan = new ChatToolItem ();
                orphan.title = str_member (data, { "name", "title", "tool", "toolName" }) ?? _("Инструмент");
                orphan.state = state;
                orphan.details = raw_source;
                add_item (orphan);
            }
            return null;
        }
        var item = tool_items.get (call_id);
        if (item == null) {
            item = new ChatToolItem ();
            item.call_id = call_id;
            item.title = str_member (data, { "name", "title", "tool", "toolName" }) ?? _("Инструмент");
            tool_items.set (call_id, item);
            add_item (item);
        }
        // аргументы из called (input-объект) — в читаемый вид вместо JSON-сырья
        if (data != null && data.has_member ("input")) {
            var in_node = data.get_member ("input");
            if (in_node != null && in_node.get_node_type () == Json.NodeType.OBJECT) {
                var fmt = OpenCodeClient.format_input_members (in_node.get_object ());
                if (fmt != "") {
                    item.input_text = fmt;
                }
            }
        }
        // вывод и текст ошибки — декодированные, с настоящими переносами
        var out = OpenCodeClient.join_text_content (data, "content");
        if (out != "") {
            item.output_text = out;
        }
        if (state == "error" && data != null && data.has_member ("error")) {
            var err_node = data.get_member ("error");
            if (err_node != null && err_node.get_node_type () == Json.NodeType.OBJECT) {
                var eo = err_node.get_object ();
                var em = eo.has_member ("message") && eo.get_member ("message").get_value_type () == typeof (string)
                    ? eo.get_string_member ("message") : null;
                if (em != null) {
                    item.message = em;
                }
            }
        }
        item.update (state, raw_source);
        resolve_tool_file (item, raw_source);
        extract_tool_diff (item, raw_source);
        return item;
    }

    // --- разрешения (permission.asked / reply) ---

    private void add_permission_from_event (Json.Object? data) {
        var rid = str_member (data, { "id" });
        if (rid == null || rid == "") {
            return;
        }
        var item = new ChatPermissionItem ();
        item.request_id = rid;
        item.action = str_member (data, { "action" }) ?? "";
        item.resources = str_list_member (data, "resources");
        item.message = str_member (data, { "message" }) ?? "";
        add_item (item);
    }

    // Восстановление незакрытых permission-запросов из GET /api/session/{sid}/permission
    public void add_permission (OpenCodePermissionInfo info) {
        var item = new ChatPermissionItem ();
        item.request_id = info.request_id;
        item.action = info.action;
        item.resources = info.resources;
        item.message = info.message;
        add_item (item);
    }

    // --- формы-опросы (вопросы question): form.created / replied / cancelled ---

    private void add_form_from_event (Json.Object? data) {
        var info = OpenCodeClient.form_from_event (data);
        if (info == null || info.fid == "") {
            return;
        }
        if (find_form (info.fid) != null) {
            return;  // дубль: мог уже прийти из REST-восстановления
        }
        add_item (new ChatFormItem (info));
    }

    // Восстановление незакрытых опросов из GET /api/session/{sid}/form
    public void add_form (OpenCodeFormInfo info) {
        if (info == null || info.fid == "" || find_form (info.fid) != null) {
            return;
        }
        add_item (new ChatFormItem (info));
    }

    public ChatFormItem? find_form (string fid) {
        for (uint i = 0; i < items.n_items; i++) {
            var it = items.get_item (i) as ChatFormItem;
            if (it != null && it.fid == fid) {
                return it;
            }
        }
        return null;
    }

    private void mark_form_settled (Json.Object? data, string state) {
        var fid = str_member (data, { "id" });
        if (fid == null || fid == "") {
            return;
        }
        var it = find_form (fid);
        if (it == null) {
            return;
        }
        var esid = str_member (data, { "sessionID" });
        if (esid != null && esid != "" && session_id != "" && esid != session_id) {
            return;
        }
        Json.Object? answer = null;
        if (data != null && data.has_member ("answer") &&
            data.get_member ("answer").get_node_type () == Json.NodeType.OBJECT) {
            answer = data.get_member ("answer").get_object ();
        }
        it.mark (state, it.summary_of (answer));
    }

    public int count_pending_permissions () {
        int n = 0;
        for (uint i = 0; i < items.n_items; i++) {
            var it = items.get_item (i) as ChatPermissionItem;
            if (it != null && it.state == "pending") {
                n++;
            }
        }
        return n;
    }

    public int count_pending_forms () {
        int n = 0;
        for (uint i = 0; i < items.n_items; i++) {
            var it = items.get_item (i) as ChatFormItem;
            if (it != null && (it.state == "pending" || it.state == "sent")) {
                n++;
            }
        }
        return n;
    }

    public void mark_permission_replied (string request_id, string state) {
        for (uint i = 0; i < items.n_items; i++) {
            var item = items.get_item (i) as ChatPermissionItem;
            if (item != null && item.request_id == request_id) {
                item.set_reply (state);
                return;
            }
        }
    }

    private void update_usage (Json.Object? data) {
        if (data == null) {
            return;
        }
        var usage = current_usage;
        uint pos;
        if (usage == null || !items.find (usage, out pos)) {
            usage = new ChatUsageItem ();
            current_usage = usage;
            add_item (usage);
        }
        var cost_node = data.get_member ("cost");
        if (cost_node != null) {
            if (cost_node.get_value_type () == typeof (double)) {
                usage.cost = data.get_double_member ("cost");
            } else if (cost_node.get_value_type () == typeof (int64)) {
                usage.cost = (double) data.get_int_member ("cost");
            }
        }
        var tokens_node = data.get_member ("tokens");
        var tokens = (tokens_node != null && tokens_node.get_node_type () == Json.NodeType.OBJECT)
            ? tokens_node.get_object () : null;
        if (tokens != null) {
            usage.tokens_input = read_int64 (tokens, "input");
            usage.tokens_output = read_int64 (tokens, "output");
            usage.tokens_reasoning = read_int64 (tokens, "reasoning");
        }
        usage.content_changed ();
    }

    private int64 read_int64 (Json.Object obj, string key) {
        if (!obj.has_member (key)) {
            return 0;
        }
        var node = obj.get_member (key);
        if (node == null) {
            return 0;
        }
        if (node.get_value_type () == typeof (int64)) {
            return obj.get_int_member (key);
        }
        if (node.get_value_type () == typeof (double)) {
            return (int64) obj.get_double_member (key);
        }
        return 0;
    }

    // -------------------------------------------------------------------
    // Батчинг автоскролла: content_changed -> stream_refreshed раз в 80 мс
    // -------------------------------------------------------------------

    private void schedule_refresh (ChatItemBase item) {
        if (refresh_source_id != 0) {
            return;
        }
        refresh_source_id = Timeout.add (80, () => {
            refresh_source_id = 0;
            stream_refreshed ();
            return Source.REMOVE;
        });
    }
}
