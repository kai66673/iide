/*
 * Тонкий HTTP-клиент v2 API opencode (libsoup3).
 * Вся работа с JSON сосредоточена здесь — слой выше не знает о формате.
 * Auth: HTTP Basic, username фиксированный "opencode", пароль — наш.
 * Замечание: v2 API помечен как Experimental — парсинг максимально lenient,
 * неизвестные поля пропускаем, ошибки не считаем фатальными.
 */

// Краткая сводка сессии из GET /api/session (для popover истории)
public class Iide.OpenCodeSessionInfo : GLib.Object {
    public string sid { get; set; default = ""; }
    public string title { get; set; default = ""; }
    public string project_id { get; set; default = ""; }
    public string location_dir { get; set; default = ""; }
    public int64 time_updated { get; set; default = 0; }
    public double cost { get; set; default = 0.0; }
}

// Одна часть истории из GET /api/session/{sid}/message, разложенная
// по ролям: user | assistant (text/reasoning) | tool
public class Iide.OpenCodeHistoryPart : GLib.Object {
    public string role { get; set; default = "assistant"; }
    public string text { get; set; default = ""; }
    public bool is_reasoning { get; set; default = false; }
    public string title { get; set; default = ""; }   // для tool
    public string state { get; set; default = ""; }   // для tool
    public string input_text { get; set; default = ""; } // аргументы tool из истории
    public string details { get; set; default = ""; } // сырой JSON part у tool
    public int64 time_created { get; set; default = 0; }
    public int seq { get; set; default = 0; }         // исходный порядок при тайт-стивах
}

// Незакрытый permission-запрос из GET /api/session/{sid}/permission
public class Iide.OpenCodePermissionInfo : GLib.Object {
    public string request_id { get; set; default = ""; }
    public string action { get; set; default = ""; }
    public string resources { get; set; default = ""; }
    public string message { get; set; default = ""; }
}

public class Iide.OpenCodeClient : GLib.Object {
    private const string LOG_DOMAIN = "OPENCODE-HTTP";

    private weak LoggerService logger;
    private Soup.Session http;

    private string base_url = "";
    private string auth_value = "";

    public bool has_endpoint { get { return base_url != ""; } }
    // projectID из последнего ответа create_session (нужен до первой активности)
    public string project_id_hint { get; private set; default = ""; }

    public OpenCodeClient (LoggerService logger) {
        this.logger = logger;
        this.http = new Soup.Session ();
    }

    public void set_endpoint (string base_url, string password) {
        this.base_url = base_url.has_suffix ("/") ? base_url.slice (0, base_url.length - 1) : base_url;
        this.auth_value = "Basic " + Base64.encode (("opencode:" + password).data);
    }

    public void clear_endpoint () {
        base_url = "";
        auth_value = "";
    }

    // Для внешних потоковых соединений (SSE) — навешивает заголовок Auth на сообщение
    public void apply_auth (Soup.Message msg) {
        if (auth_value != "") {
            msg.get_request_headers ().append ("Authorization", auth_value);
        }
    }

    // ---------------------------------------------------------------
    // Базовый запрос: возвращает корень разобранного JSON или null при ошибке
    // ---------------------------------------------------------------

    private async Json.Node? request_json (string method, string path, string? body) {
        if (base_url == "") {
            return null;
        }
        var msg = new Soup.Message (method, base_url + path);
        apply_auth (msg);
        if (body != null) {
            msg.set_request_body_from_bytes ("application/json", new Bytes (body.data));
        }
        try {
            var ins = yield http.send_async (msg, Priority.DEFAULT, null);
            var din = new DataInputStream (ins);
            var sb = new StringBuilder ();
            size_t len;
            string? line;
            while ((line = yield din.read_line_utf8_async (Priority.DEFAULT, null, out len)) != null) {
                sb.append (line);
                sb.append_c ('\n');
            }
            if (sb.str == null || sb.len == 0) {
                return null;
            }
            var parser = new Json.Parser ();
            parser.load_from_data (sb.str, -1);
            return parser.steal_root ();
        } catch (GLib.Error e) {
            // Для HTTP >= 400 libsoup бросает исключение — фиксируем статус ответа
            logger.warning (LOG_DOMAIN, "%s %s: [%u] %s".printf (method, path, msg.status_code, e.message));
            return null;
        }
    }

    // Пройти по цепочке членов объекта и вернуть строку по последнему ключу
    private string? walk_string (Json.Node? node, string[] keys) {
        var cur = node;
        for (int i = 0; i < keys.length && cur != null; i++) {
            if (cur.get_node_type () != Json.NodeType.OBJECT) {
                return null;
            }
            cur = cur.get_object ().get_member (keys[i]);
        }
        if (cur == null || cur.get_value_type () != typeof (string)) {
            return null;
        }
        return cur.get_string ();
    }

    // ---------------------------------------------------------------
    // Эндпоинты
    // ---------------------------------------------------------------

    public async bool health_check () {
        var root = yield request_json ("GET", "/api/info", null);
        return root != null;
    }

    public async string? create_session () {
        var root = yield request_json ("POST", "/api/session", "{}");
        if (root == null) {
            return null;
        }
        var pid = walk_string (root, { "data", "projectID" });
        if (pid != null && pid != "") {
            project_id_hint = pid;
        }
        return walk_string (root, { "data", "id" });
    }

    // Тело промпта v2: {"text": "..."} (v1-формат с parts больше не принимается)
    public async bool send_prompt (string session_id, string text) {
        var builder = new Json.Builder ();
        builder.begin_object ();
        builder.set_member_name ("text");
        builder.add_string_value (text);
        builder.end_object ();
        var generator = new Json.Generator ();
        generator.root = builder.get_root ();
        var body = generator.to_data (null);

        var root = yield request_json ("POST", "/api/session/" + session_id + "/prompt", body);
        return root != null;
    }

    public async bool interrupt_session (string session_id) {
        var root = yield request_json ("POST", "/api/session/" + session_id + "/interrupt", "{}");
        return root != null;
    }

    // decision: once | always | reject (Enum Permission.Reply из OpenAPI)
    public async bool reply_permission (string session_id, string request_id, string decision) {
        var body = "{\"decision\":\"" + decision + "\"}";
        var root = yield request_json ("POST", "/api/session/" + session_id +
                                       "/permission/" + request_id + "/reply", body);
        return root != null;
    }

    public async Gee.ArrayList<OpenCodePermissionInfo> list_permissions (string session_id) {
        var result = new Gee.ArrayList<OpenCodePermissionInfo> ();
        var root = yield request_json ("GET", "/api/session/" + session_id + "/permission", null);
        foreach (var element in data_array (root)) {
            if (element.get_node_type () != Json.NodeType.OBJECT) {
                continue;
            }
            var o = element.get_object ();
            var rid = string_member (o, "id");
            if (rid == null || rid == "") {
                continue;
            }
            var info = new OpenCodePermissionInfo ();
            info.request_id = rid;
            info.action = string_member (o, "action") ?? "";
            var node = o.has_member ("resources") ? o.get_member ("resources") : null;
            if (node != null && node.get_node_type () == Json.NodeType.ARRAY) {
                var parts = new Gee.ArrayList<string> ();
                foreach (var el in node.get_array ().get_elements ()) {
                    if (el.get_value_type () == typeof (string)) {
                        parts.add (el.get_string ());
                    }
                }
                info.resources = string.joinv (", ", parts.to_array ());
            }
            info.message = string_member (o, "message") ?? "";
            result.add (info);
        }
        return result;
    }

    // GET /api/session — список сессий (сервер отдаёт глобальный список,
    // фильтрация по проекту — на уровне сервиса)
    public async Gee.ArrayList<OpenCodeSessionInfo> list_sessions () {
        var result = new Gee.ArrayList<OpenCodeSessionInfo> ();
        var root = yield request_json ("GET", "/api/session", null);
        foreach (var element in data_array (root)) {
            if (element.get_node_type () != Json.NodeType.OBJECT) {
                continue;
            }
            var o = element.get_object ();
            var info = new OpenCodeSessionInfo ();
            info.sid = string_member (o, "id") ?? "";
            if (info.sid == "") {
                continue;
            }
            info.title = string_member (o, "title") ?? "";
            info.project_id = string_member (o, "projectID") ?? "";
            var loc = object_member (o, "location");
            if (loc != null) {
                info.location_dir = string_member (loc, "directory") ?? "";
            }
            var time = object_member (o, "time");
            if (time != null) {
                info.time_updated = int64_member (time, "updated");
                if (info.time_updated == 0) {
                    info.time_updated = int64_member (time, "created");
                }
            }
            var cost_node = o.has_member ("cost") ? o.get_member ("cost") : null;
            if (cost_node != null &&
                (cost_node.get_value_type () == typeof (double) || cost_node.get_value_type () == typeof (int64))) {
                info.cost = cost_node.get_double ();
            }
            result.add (info);
        }
        return result;
    }

    // GET /api/session/{sid}/message — история сообщений, разложенная в
    // плоский список частей в хронологическом порядке
    public async Gee.ArrayList<OpenCodeHistoryPart> list_messages (string session_id) {
        var parts = new Gee.ArrayList<OpenCodeHistoryPart> ();
        var root = yield request_json ("GET", "/api/session/" + session_id + "/message", null);
        int seq = 0;
        foreach (var element in data_array (root)) {
            if (element.get_node_type () != Json.NodeType.OBJECT) {
                continue;
            }
            var m = element.get_object ();
            var msg_type = string_member (m, "type") ?? "";
            int64 msg_time = 0;
            var time = object_member (m, "time");
            if (time != null) {
                msg_time = int64_member (time, "created");
            }
            switch (msg_type) {
            case "user":
                var part = new OpenCodeHistoryPart ();
                part.role = "user";
                part.text = string_member (m, "text") ?? "";
                part.time_created = msg_time;
                part.seq = seq++;
                parts.add (part);
                break;
            case "assistant":
                var content = m.has_member ("content") ? m.get_member ("content") : null;
                // content может быть массивом частей (проверено: reasoning/text)
                if (content != null && content.get_node_type () == Json.NodeType.ARRAY) {
                    foreach (var p in content.get_array ().get_elements ()) {
                        if (p.get_node_type () != Json.NodeType.OBJECT) {
                            continue;
                        }
                        var po = p.get_object ();
                        var kind = string_member (po, "type") ?? "";
                        var hp = new OpenCodeHistoryPart ();
                        hp.time_created = msg_time;
                        hp.seq = seq++;
                        switch (kind) {
                        case "text":
                            hp.role = "assistant";
                            hp.text = string_member (po, "text") ?? "";
                            parts.add (hp);
                            break;
                        case "reasoning":
                            hp.role = "assistant";
                            hp.is_reasoning = true;
                            hp.text = string_member (po, "text") ?? "";
                            parts.add (hp);
                            break;
                        default:
                            if (kind.contains ("tool")) {
                                // формы tool-part в v2.4.5 не наблюдались — берём
                                // что есть, сырой part уходит в details для отладки
                                hp.role = "tool";
                                hp.title = string_member (po, "tool") ??
                                           string_member (po, "name") ??
                                           string_member (po, "callID") ?? kind;
                                var state_node = po.has_member ("state") ? po.get_member ("state") : null;
                                if (state_node != null && state_node.get_node_type () == Json.NodeType.VALUE) {
                                    hp.state = state_node.get_value_type () == typeof (string)
                                        ? state_node.get_string () : "unknown";
                                } else if (state_node != null && state_node.get_node_type () == Json.NodeType.OBJECT) {
                                    var so = state_node.get_object ();
                                    var status = string_member (so, "status") ?? "unknown";
                                    // в сообщениях истории статус "completed" (OpenAPI ToolState)
                                    hp.state = status == "completed" ? "success" : status;
                                    var in_node = so.has_member ("input") ? so.get_member ("input") : null;
                                    if (in_node != null) {
                                        if (in_node.get_value_type () == typeof (string)) {
                                            hp.input_text = in_node.get_string ();
                                        } else if (in_node.get_node_type () == Json.NodeType.OBJECT) {
                                            var gen_in = new Json.Generator ();
                                            gen_in.root = in_node;
                                            hp.input_text = gen_in.to_data (null);
                                        }
                                    }
                                }
                                var gen = new Json.Generator ();
                                gen.root = p;
                                hp.details = gen.to_data (null);
                                parts.add (hp);
                            } else {
                                logger.debug (LOG_DOMAIN, "Неизвестный тип part в истории: " + kind);
                            }
                            break;
                        }
                    }
                }
                break;
            default:
                // "idle" и прочие служебные записи в чат не идут
                break;
            }
        }
        // ответ сервера не упорядочен (проверено) — сортируем по времени,
        // при равенстве сохраняем исходный порядок через seq
        parts.sort ((a, b) => {
            if (a.time_created != b.time_created) {
                return a.time_created < b.time_created ? -1 : 1;
            }
            return a.seq - b.seq;
        });
        return parts;
    }

    private Gee.ArrayList<Json.Node> data_array (Json.Node? root) {
        var result = new Gee.ArrayList<Json.Node> ();
        if (root == null || root.get_node_type () != Json.NodeType.OBJECT) {
            return result;
        }
        var data = root.get_object ().get_member ("data");
        if (data == null || data.get_node_type () != Json.NodeType.ARRAY) {
            return result;
        }
        foreach (var node in data.get_array ().get_elements ()) {
            result.add (node);
        }
        return result;
    }

    private string? string_member (Json.Object obj, string key) {
        if (!obj.has_member (key)) {
            return null;
        }
        var node = obj.get_member (key);
        if (node == null || node.get_value_type () != typeof (string)) {
            return null;
        }
        return node.get_string ();
    }

    private Json.Object? object_member (Json.Object obj, string key) {
        if (!obj.has_member (key)) {
            return null;
        }
        var node = obj.get_member (key);
        if (node == null || node.get_node_type () != Json.NodeType.OBJECT) {
            return null;
        }
        return node.get_object ();
    }

    private int64 int64_member (Json.Object obj, string key) {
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

    public async Gee.ArrayList<string> list_agents () {
        var result = new Gee.ArrayList<string> ();
        var root = yield request_json ("GET", "/api/agent", null);
        collect_ids (root, result);
        return result;
    }

    public async Gee.ArrayList<string> list_models () {
        var result = new Gee.ArrayList<string> ();
        var root = yield request_json ("GET", "/api/model", null);
        collect_ids (root, result);
        return result;
    }

    private void collect_ids (Json.Node? root, Gee.ArrayList<string> target) {
        if (root == null || root.get_node_type () != Json.NodeType.OBJECT) {
            return;
        }
        var data = root.get_object ().get_member ("data");
        if (data == null || data.get_node_type () != Json.NodeType.ARRAY) {
            return;
        }
        foreach (var element in data.get_array ().get_elements ()) {
            if (element.get_node_type () != Json.NodeType.OBJECT) {
                continue;
            }
            var obj = element.get_object ();
            if (obj.has_member ("id") && obj.get_member ("id").get_value_type () == typeof (string)) {
                target.add (obj.get_string_member ("id"));
            }
        }
    }
}
