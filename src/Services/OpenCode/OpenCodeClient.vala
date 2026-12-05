/*
 * Тонкий HTTP-клиент v2 API opencode (libsoup3).
 * Вся работа с JSON сосредоточена здесь — слой выше не знает о формате.
 * Auth: HTTP Basic, username фиксированный "opencode", пароль — наш.
 * Замечание: v2 API помечен как Experimental — парсинг максимально lenient,
 * неизвестные поля пропускаем, ошибки не считаем фатальными.
 */

public class Iide.OpenCodeClient : GLib.Object {
    private const string LOG_DOMAIN = "OPENCODE-HTTP";

    private weak LoggerService logger;
    private Soup.Session http;

    private string base_url = "";
    private string auth_value = "";

    public bool has_endpoint { get { return base_url != ""; } }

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
