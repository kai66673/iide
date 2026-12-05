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
    // содержимое изменилось — модель батчит обновления через items_changed
    public signal void content_changed ();
}

// Пользовательское сообщение (правый «пузырёк»)
public class Iide.ChatUserItem : Iide.ChatItemBase {
    public string text { get; private set; default = ""; }
    public ChatUserItem (string text) { this.text = text; }
}

// Текст ассистента или рассуждения — стримится дельтами
public class Iide.ChatTextItem : ChatItemBase {
    public string text { get; set; default = ""; }
    public bool is_reasoning { get; set; default = false; }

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
    public string input_text { get; set; default = ""; }   // аргументы (input.ended/called)
    public string details { get; set; default = ""; }      // сырой JSON для отладки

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

    private weak WindowSession session;
    private weak LoggerService logger;

    private string session_id = "";
    private weak ChatTextItem? current_text = null;
    private weak ChatTextItem? current_reasoning = null;
    private weak ChatStatusItem? current_status = null;
    private weak ChatUsageItem? current_usage = null;

    private Gee.HashMap<string, ChatToolItem> tool_items;
    private Gee.ArrayList<ChatItemBase> dirty;
    private uint refresh_source_id = 0;

    public OpenCodeChatModel (WindowSession session) {
        this.session = session;
        this.logger = session.logger_service;
        this.items = new GLib.ListStore (typeof (ChatItemBase));
        this.tool_items = new Gee.HashMap<string, ChatToolItem> ();
        this.dirty = new Gee.ArrayList<ChatItemBase> ();
    }

    public void attach_session (string sid) {
        session_id = sid;
    }

    public void new_conversation () {
        items.remove_all ();
        tool_items.clear ();
        current_text = null;
        current_reasoning = null;
        current_status = null;
        current_usage = null;
        dirty.clear ();
    }

    public void add_user_message (string text) {
        add_item (new ChatUserItem (text));
    }

    // Заполнение списка разложенной историей из REST (см. OpenCodeClient.list_messages)
    public void replay (Gee.ArrayList<OpenCodeHistoryPart> parts) {
        new_conversation ();
        foreach (var p in parts) {
            switch (p.role) {
            case "user":
                add_item (new ChatUserItem (p.text));
                break;
            case "tool":
                var tool = new ChatToolItem ();
                tool.title = p.title != "" ? p.title : _("Инструмент");
                tool.state = p.state != "" ? p.state : "unknown";
                tool.input_text = p.input_text;
                tool.details = p.details;
                add_item (tool);
                break;
            default:
                var item = new ChatTextItem ();
                item.is_reasoning = p.is_reasoning;
                item.text = p.text;
                add_item (item);
                break;
            }
        }
        logger.info (LOG_DOMAIN, "История подгружена: частей %d, сессия %s".printf (parts.size, session_id));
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
        // фильтруем события чужих сессий
        string? sid = str_member (data, { "sessionID" });
        if (sid != null && session_id != "" && sid != session_id) {
            return;
        }

        switch (type) {
        case "session.execution.started":
            current_text = null;
            current_reasoning = null;
            current_usage = null;
            var status = new ChatStatusItem (_("Выполняется…"));
            current_status = status;
            add_item (status);
            break;
        case "session.execution.succeeded":
            finish_status (_("Готово"));
            break;
        case "session.execution.failed":
            finish_status (_("Ошибка"));
            break;
        case "session.execution.interrupted":
            finish_status (_("Прервано"));
            break;
        case "session.text.started":
            var assistant = new ChatTextItem ();
            current_text = assistant;
            add_item (assistant);
            break;
        case "session.text.delta":
            append_delta (ref current_text, data, false);
            break;
        case "session.text.ended":
            current_text = null;
            break;
        case "session.reasoning.started":
            var reasoning = new ChatTextItem ();
            reasoning.is_reasoning = true;
            current_reasoning = reasoning;
            add_item (reasoning);
            break;
        case "session.reasoning.delta":
            append_delta (ref current_reasoning, data, true);
            break;
        case "session.reasoning.ended":
            current_reasoning = null;
            break;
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
                    item.input_text = input_full;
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
        case "session.usage.updated":
            update_usage (data);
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

    private void append_delta (ref weak ChatTextItem? target, Json.Object? data, bool create_if_missing) {
        var delta = str_member (data, { "text", "delta", "content" });
        if (delta == null) {
            return;
        }
        var item = target;
        if (item == null && create_if_missing) {
            item = new ChatTextItem ();
            target = item;
            add_item (item);
        }
        if (item != null) {
            item.append_delta (delta);
        }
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
        item.update (state, raw_source);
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
    // Батчинг обновлений: content_changed -> items_changed по позиции
    // -------------------------------------------------------------------

    private void schedule_refresh (ChatItemBase item) {
        if (!dirty.contains (item)) {
            dirty.add (item);
        }
        if (refresh_source_id != 0) {
            return;
        }
        refresh_source_id = Timeout.add (80, () => {
            refresh_source_id = 0;
            flush_dirty ();
            return Source.REMOVE;
        });
    }

    private void flush_dirty () {
        var batch = dirty;
        dirty = new Gee.ArrayList<ChatItemBase> ();
        foreach (var item in batch) {
            uint position;
            if (items.find (item, out position)) {
                items.items_changed (position, 1, 1);
            }
        }
    }
}
