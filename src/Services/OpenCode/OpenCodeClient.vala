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
    public string agent { get; set; default = ""; }        // режим сессии (build/plan/...)
    public string model_id { get; set; default = ""; }
    public string model_provider { get; set; default = ""; }
    public int64 tok_input { get; set; default = 0; }
    public int64 tok_output { get; set; default = 0; }
    public int64 tok_reasoning { get; set; default = 0; }
    public int64 tok_cache_read { get; set; default = 0; }
    public int64 tok_cache_write { get; set; default = 0; }
    // проставляется сервис-слоем: сессия относится к текущему проекту
    public bool in_project { get; set; default = false; }
}

// Форма-опрос из form.created / GET /api/session/{sid}/form — так v2
// отдаёт вопросы инструмента question: fields[] c key/title/description/type,
// у string-поля есть options[{value,label,description}] и custom:true
// (разрешён свой вариант). Формы подтверждены живым прогоном 05.12.2026.
public class Iide.OpenCodeFormOption : GLib.Object {
    public string value { get; set; default = ""; }
    public string label { get; set; default = ""; }
    public string description { get; set; default = ""; }
}

public class Iide.OpenCodeFormField : GLib.Object {
    public string key { get; set; default = ""; }
    public string title { get; set; default = ""; }
    public string description { get; set; default = ""; }
    public string field_type { get; set; default = "string"; }  // string|number|integer|boolean|multiselect
    public string placeholder { get; set; default = ""; }
    public bool required { get; set; default = true; }
    public bool custom { get; set; default = false; }
    public Gee.ArrayList<OpenCodeFormOption> options = new Gee.ArrayList<OpenCodeFormOption> ();
}

public class Iide.OpenCodeFormInfo : GLib.Object {
    public string fid { get; set; default = ""; }
    public string session_id { get; set; default = ""; }
    public string title { get; set; default = ""; }
    public string kind { get; set; default = ""; }        // metadata.kind — "question"
    public Gee.ArrayList<OpenCodeFormField> fields = new Gee.ArrayList<OpenCodeFormField> ();
}

// Агент (режим) из GET /api/agent
public class Iide.OpenCodeAgentInfo : GLib.Object {
    public string id { get; set; default = ""; }
    public string name { get; set; default = ""; }
    public string description { get; set; default = ""; }
    public string mode { get; set; default = ""; }   // primary | subagent
    public bool hidden { get; set; default = false; }
}

// Команда из GET /api/command (серверные + кастомные)
public class Iide.OpenCodeCommandInfo : GLib.Object {
    public string name { get; set; default = ""; }
    public string description { get; set; default = ""; }
}

// Одна часть истории из GET /api/session/{sid}/message, разложенная
// по ролям: user | assistant (text/reasoning) | tool
public class Iide.OpenCodeHistoryPart : GLib.Object {
    public string role { get; set; default = "assistant"; }
    public string msg_id { get; set; default = ""; }   // id сообщения (для undo/revert)
    // модель assistant-сообщения (для лимита контекста)
    public string model_id { get; set; default = ""; }
    public string model_provider { get; set; default = ""; }
    // токены assistant-сообщения (input/output/reasoning/cache.read) —
    // снимок шага, из msg.tokens (форма подтверждена дампом)
    public int64 tok_input { get; set; default = 0; }
    public int64 tok_output { get; set; default = 0; }
    public int64 tok_reasoning { get; set; default = 0; }
    public int64 tok_cache_read { get; set; default = 0; }
    public int64 tok_cache_write { get; set; default = 0; }
    public string text { get; set; default = ""; }
    public bool is_reasoning { get; set; default = false; }
    public string title { get; set; default = ""; }   // для tool
    public string state { get; set; default = ""; }   // для tool
    public string input_text { get; set; default = ""; } // аргументы tool из истории
    public string output_text { get; set; default = ""; } // для tool: результат (state.content[])
    public string details { get; set; default = ""; } // сырой JSON part у tool
    public string call_id { get; set; default = ""; } // tool id из истории (= callID в SSE)
    // подпись вложений user-сообщения («📎 foo.vala:10-12») — собирается из
    // files[].source.uri истории, тем же форматом, что и при живой отправке
    public string attach { get; set; default = ""; }
    public int64 time_created { get; set; default = 0; }
    public int64 time_start { get; set; default = 0; }   // для reasoning-частей:
    public int64 time_end { get; set; default = 0; }     // длительность размышлений
    public int seq { get; set; default = 0; }         // исходный порядок при тайт-стивах
    // часть принадлежит ассистентскому сообщению, у которого time.completed ещё
    // не выставлен, т.е. обмен идёт прямо сейчас (замер mid-run: completed=null,
    // text подкладывается по мере стриминга, reasoning — пустой до ended).
    // По этому флагу replay понимает, какой хвост подхватывать живым дельтам
    public bool in_flight { get; set; default = false; }
}

// Незакрытый permission-запрос из GET /api/session/{sid}/permission
public class Iide.OpenCodePermissionInfo : GLib.Object {
    public string request_id { get; set; default = ""; }
    public string action { get; set; default = ""; }
    public string resources { get; set; default = ""; }
    public string message { get; set; default = ""; }
}

// Изменение файла из GET /api/session/{sid}/diff (FileDiff.Info). Путь —
// относительно VCS-корня; diff работает только для сессий, чей location лежит
// в git-репозитории (для /home/kai без git сервер всегда отдаёт пустой список)
public class Iide.OpenCodeDiffInfo : GLib.Object {
    public string file { get; set; default = ""; }
    public string patch { get; set; default = ""; }      // unified diff (Index/@@)
    public int additions { get; set; default = 0; }
    public int deletions { get; set; default = 0; }
    public string status { get; set; default = ""; }     // added | deleted | modified
    public bool more { get; set; default = false; }      // сервер обрезал патч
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
    // версия сервера из последнего успешного health-check (/api.info "version") —
    // индикатор режима общего сервиса и сверка со stale-регистрацией
    public string server_version { get; private set; default = ""; }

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
                // 2xx без тела (204 No Content — PATCH /api/session/{sid},
                // POST .../agent) — это успех, а не ошибка: отдаём пустой объект
                if (msg.status_code >= 200 && msg.status_code < 300) {
                    var empty_parser = new Json.Parser ();
                    empty_parser.load_from_data ("{}", -1);
                    return empty_parser.steal_root ();
                }
                logger.warning (LOG_DOMAIN, "%s %s: пустой ответ [%u]".printf (
                    method, path, msg.status_code));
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
        if (root == null) {
            return false;
        }
        if (root.get_node_type () == Json.NodeType.OBJECT) {
            var v = string_member (root.get_object (), "version");
            if (v != null && v != "") {
                server_version = v;
            }
        }
        return true;
    }

    // agent — режим (build/plan), сразу при создании сессии.
    // location_dir — явный location для общего сервиса (его cwd не привязан
    // к проекту); для выделенного serve обычно null — сервер уже в проекте
    public async string? create_session (string? agent = null, string? location_dir = null) {
        var builder = new Json.Builder ();
        builder.begin_object ();
        if (agent != null && agent != "") {
            builder.set_member_name ("agent");
            builder.add_string_value (agent);
        }
        if (location_dir != null && location_dir != "") {
            builder.set_member_name ("location");
            builder.begin_object ();
            builder.set_member_name ("directory");
            builder.add_string_value (location_dir);
            builder.end_object ();
        }
        builder.end_object ();
        var generator = new Json.Generator ();
        generator.root = builder.get_root ();
        var root = yield request_json ("POST", "/api/session", generator.to_data (null));
        if (root == null) {
            return null;
        }
        var pid = walk_string (root, { "data", "projectID" });
        if (pid != null && pid != "") {
            project_id_hint = pid;
        }
        return walk_string (root, { "data", "id" });
    }

    // Тело промпта v2: {"text": "..."} (v1-формат с parts больше не принимается).
    // message_id — опциональный клиентский идемпотентный id: сервер создаёт
    // user-сообщение с ним же и эхо-событие session.inbox.enqueued несёт
    // inboxID == этот id (проверено curl) — по нему ChatModel не дублирует
    // собственное сообщение и различает внешние (TUI/CLI).
    // Возвращает id сообщения (или переданный, или серверный) либо null при ошибке.
    public async string? send_prompt (string session_id, string text, string? message_id = null,
                                      string[]? file_uris = null) {
        var builder = new Json.Builder ();
        builder.begin_object ();
        builder.set_member_name ("text");
        builder.add_string_value (text);
        if (message_id != null && message_id != "") {
            builder.set_member_name ("id");
            builder.add_string_value (message_id);
        }
        // PromptInput.FileAttachment: uri — file:-URL, для текстового файла можно
        // дать диапазон строк: file:///path?start=N&end=M (схема /prompt, v2.4.5).
        // Так выделение/диагностика попадают в контекст модели как файл, а не
        // как пересказанный текст
        if (file_uris != null && file_uris.length > 0) {
            builder.set_member_name ("files");
            builder.begin_array ();
            foreach (var uri in file_uris) {
                if (uri == "") {
                    continue;
                }
                builder.begin_object ();
                builder.set_member_name ("uri");
                builder.add_string_value (uri);
                builder.end_object ();
            }
            builder.end_array ();
        }
        builder.end_object ();
        var generator = new Json.Generator ();
        generator.root = builder.get_root ();
        var body = generator.to_data (null);

        var root = yield request_json ("POST", "/api/session/" + session_id + "/prompt", body);
        if (root == null) {
            return null;
        }
        var sid_ret = walk_string (root, { "data", "id" });
        if (sid_ret != null && sid_ret != "") {
            return sid_ret;
        }
        return (message_id != null && message_id != "") ? message_id : "";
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

    // --- режимы (агенты): GET /api/agent, POST /api/session/{sid}/agent ---

    public async Gee.ArrayList<OpenCodeAgentInfo> fetch_agents () {
        var result = new Gee.ArrayList<OpenCodeAgentInfo> ();
        var root = yield request_json ("GET", "/api/agent", null);
        foreach (var element in data_array (root)) {
            if (element.get_node_type () != Json.NodeType.OBJECT) {
                continue;
            }
            var o = element.get_object ();
            var info = new OpenCodeAgentInfo ();
            info.id = string_member (o, "id") ?? "";
            info.name = string_member (o, "name") ?? info.id;
            info.description = string_member (o, "description") ?? "";
            info.mode = string_member (o, "mode") ?? "";
            var hn = o.has_member ("hidden") ? o.get_member ("hidden") : null;
            info.hidden = hn != null && hn.get_value_type () == typeof (bool) && hn.get_boolean ();
            if (info.id != "") {
                result.add (info);
            }
        }
        return result;
    }

    public async bool set_session_agent (string session_id, string agent) {
        var body = "{\"agent\":\"" + agent + "\"}";
        var root = yield request_json ("POST", "/api/session/" + session_id + "/agent", body);
        return root != null;
    }

    // --- серверные команды: GET /api/command, POST /api/session/{sid}/command ---

    public async Gee.ArrayList<OpenCodeCommandInfo> fetch_commands () {
        var result = new Gee.ArrayList<OpenCodeCommandInfo> ();
        var root = yield request_json ("GET", "/api/command", null);
        foreach (var element in data_array (root)) {
            if (element.get_node_type () != Json.NodeType.OBJECT) {
                continue;
            }
            var o = element.get_object ();
            var info = new OpenCodeCommandInfo ();
            info.name = string_member (o, "name") ?? "";
            info.description = string_member (o, "description") ?? "";
            if (info.name != "") {
                result.add (info);
            }
        }
        return result;
    }

    // name + text (аргументы команды) — OpenAPI /api/session/{sid}/command;
    // null при ошибке, "" при успехе
    public async string? execute_command (string session_id, string name, string args) {
        var builder = new Json.Builder ();
        builder.begin_object ();
        builder.set_member_name ("name");
        builder.add_string_value (name);
        builder.set_member_name ("text");
        builder.add_string_value (args);
        builder.end_object ();
        var generator = new Json.Generator ();
        generator.root = builder.get_root ();
        var root = yield request_json ("POST", "/api/session/" + session_id + "/command",
                                       generator.to_data (null));
        if (root == null) {
            return null;
        }
        // ошибка — тегированный объект {_tag: CommandExecutionError/CommandNotFound}
        if (root.get_node_type () == Json.NodeType.OBJECT &&
            root.get_object ().has_member ("_tag")) {
            return null;
        }
        return "";
    }

    // --- формы-опросы (вопросы инструмента question) ---
    // GET /api/session/{sid}/form — только незакрытые (после ответа форма
    // из списка исчезает, это проверено прогоном)

    public async Gee.ArrayList<OpenCodeFormInfo> list_forms (string session_id) {
        var result = new Gee.ArrayList<OpenCodeFormInfo> ();
        var root = yield request_json ("GET", "/api/session/" + session_id + "/form", null);
        foreach (var element in data_array (root)) {
            var info = parse_form (element);
            if (info != null && info.fid != "") {
                result.add (info);
            }
        }
        return result;
    }

    // form.created: data = {form: {...}} — форма лежит внутри "form"
    public static OpenCodeFormInfo? form_from_event (Json.Object? data) {
        if (data == null) {
            return null;
        }
        var node = data.has_member ("form") ? data.get_member ("form") : null;
        return parse_form (node);
    }

    // Сессия, к которой относится кадр потока. sessionID лежит на верхнем уровне
    // data, КРОМЕ form.created — там он вложен в data.form (замер по живым кадрам
    // v2.4.5: 4 из 4 кадров form.created вложенные, все прочие типы верхом). Один
    // уровень вложенности покрывает и form.*, и permission.* с теми же обёртками
    public static string? event_sid (Json.Object? data) {
        if (data == null) {
            return null;
        }
        string? top = string_member (data, "sessionID");
        if (top != null && top != "") {
            return top;
        }
        string[] wrappers = { "form", "permission", "info" };
        foreach (string key in wrappers) {
            var o = object_member (data, key);
            if (o != null) {
                string? nested = string_member (o, "sessionID");
                if (nested != null && nested != "") {
                    return nested;
                }
            }
        }
        return null;
    }

    private static OpenCodeFormInfo? parse_form (Json.Node? node) {
        if (node == null || node.get_node_type () != Json.NodeType.OBJECT) {
            return null;
        }
        var o = node.get_object ();
        var info = new OpenCodeFormInfo ();
        info.fid = string_member (o, "id") ?? "";
        info.session_id = string_member (o, "sessionID") ?? "";
        info.title = string_member (o, "title") ?? "";
        var meta = object_member (o, "metadata");
        if (meta != null) {
            info.kind = string_member (meta, "kind") ?? "";
        }
        var fields = o.has_member ("fields") ? o.get_member ("fields") : null;
        if (fields != null && fields.get_node_type () == Json.NodeType.ARRAY) {
            foreach (var f in fields.get_array ().get_elements ()) {
                if (f.get_node_type () != Json.NodeType.OBJECT) {
                    continue;
                }
                var fo = f.get_object ();
                var fd = new OpenCodeFormField ();
                fd.key = string_member (fo, "key") ?? "";
                fd.title = string_member (fo, "title") ?? "";
                fd.description = string_member (fo, "description") ?? "";
                fd.field_type = string_member (fo, "type") ?? "string";
                fd.placeholder = string_member (fo, "placeholder") ?? "";
                var req = fo.has_member ("required") ? fo.get_member ("required") : null;
                fd.required = req == null || (req.get_value_type () == typeof (bool) &&
                                              req.get_boolean ());
                var cust = fo.has_member ("custom") ? fo.get_member ("custom") : null;
                fd.custom = cust != null && cust.get_value_type () == typeof (bool) &&
                            cust.get_boolean ();
                var opts = fo.has_member ("options") ? fo.get_member ("options") : null;
                if (opts != null && opts.get_node_type () == Json.NodeType.ARRAY) {
                    foreach (var op in opts.get_array ().get_elements ()) {
                        if (op.get_node_type () != Json.NodeType.OBJECT) {
                            continue;
                        }
                        var oo = op.get_object ();
                        var opt = new OpenCodeFormOption ();
                        opt.value = string_member (oo, "value") ?? "";
                        opt.label = string_member (oo, "label") ?? opt.value;
                        opt.description = string_member (oo, "description") ?? "";
                        if (opt.value != "") {
                            fd.options.add (opt);
                        }
                    }
                }
                if (fd.key != "") {
                    info.fields.add (fd);
                }
            }
        }
        return info;
    }

    // POST /api/session/{sid}/form/{fid}/reply телом {"answer":{key:value}} —
    // ответ 204 No Content; value: строка/число/bool/массив строк (multiselect)
    public async bool reply_form (string session_id, string form_id, string answer_json) {
        var root = yield request_json ("POST", "/api/session/" + session_id + "/form/" +
                                       form_id + "/reply", "{\"answer\":" + answer_json + "}");
        return root != null;
    }

    // DELETE /api/session/{sid}/form/{fid} — отмена (мяч возвращается модели
    // с текстом message в query)
    public async bool cancel_form (string session_id, string form_id, string message) {
        var path = "/api/session/" + session_id + "/form/" + form_id;
        if (message != "") {
            path += "?message=" + GLib.Uri.escape_string (message, "+", false);
        }
        var root = yield request_json ("DELETE", path, null);
        return root != null;
    }

    // --- переименование сессии (TUI /rename — клиентская, REST PATCH) ---

    public async bool set_session_title (string session_id, string title) {
        var builder = new Json.Builder ();
        builder.begin_object ();
        builder.set_member_name ("title");
        builder.add_string_value (title);
        builder.end_object ();
        var generator = new Json.Generator ();
        generator.root = builder.get_root ();
        var root = yield request_json ("PATCH", "/api/session/" + session_id, generator.to_data (null));
        return root != null;
    }

    // --- контекст: POST compact, undo через revert stage+commit ---

    // удаление сессии (DELETE /api/session/{sid} → 204, проверено curl)
    public async bool delete_session (string session_id) {
        var root = yield request_json ("DELETE", "/api/session/" + session_id, null);
        return root != null;
    }

    public async bool compact_session (string session_id) {
        var root = yield request_json ("POST", "/api/session/" + session_id + "/compact", "{}");
        return root != null;
    }

    public async bool revert_stage (string session_id, string message_id) {
        var body = "{\"messageID\":\"" + message_id + "\"}";
        var root = yield request_json ("POST", "/api/session/" + session_id + "/revert/stage", body);
        return root != null;
    }

    public async bool revert_commit (string session_id) {
        var root = yield request_json ("POST", "/api/session/" + session_id + "/revert/commit", "{}");
        return root != null;
    }

    // Лимит контекста модели из GET /api/config (data — список файлов конфигов
    // с резолвингом; provider[pid].models[mid].limit.context)
    public async int64 get_model_context_limit (string provider_id, string model_id) {
        if (provider_id == "" || model_id == "") {
            return 0;
        }
        var root = yield request_json ("GET", "/api/config", null);
        if (root == null) {
            return 0;
        }
        // GET /api/config отдаёт голый массив Config.Entry; само содержимое
        // конфига лежит в члене "info" (проверено curl), провайдеры — "providers"
        foreach (var entry in data_array (root)) {
            if (entry.get_node_type () != Json.NodeType.OBJECT) {
                continue;
            }
            var config = entry.get_object ().get_member ("info");
            if (config == null || config.get_node_type () != Json.NodeType.OBJECT) {
                config = entry.get_object ().get_member ("config");
            }
            if (config == null || config.get_node_type () != Json.NodeType.OBJECT) {
                continue;
            }
            var provider_root = config.get_object ().get_member ("providers");
            if (provider_root == null || provider_root.get_node_type () != Json.NodeType.OBJECT) {
                provider_root = config.get_object ().get_member ("provider");
            }
            if (provider_root == null || provider_root.get_node_type () != Json.NodeType.OBJECT) {
                continue;
            }
            var provider_node = provider_root.get_object ().get_member (provider_id);
            if (provider_node == null || provider_node.get_node_type () != Json.NodeType.OBJECT) {
                continue;
            }
            int64 found = walk_model_limit (provider_node.get_object (), model_id);
            if (found > 0) {
                return found;
            }
        }
        return 0;
    }

    // Модель по умолчанию из резолвнутого конфига (строка "provider/model-id") —
    // fallback, когда сессия ещё ничего не выполнила и model не проставлен
    public async string[]? default_model () {
        var root = yield request_json ("GET", "/api/config", null);
        foreach (var entry in data_array (root)) {
            if (entry.get_node_type () != Json.NodeType.OBJECT) {
                continue;
            }
            var config = entry.get_object ().get_member ("info");
            if (config == null || config.get_node_type () != Json.NodeType.OBJECT) {
                config = entry.get_object ().get_member ("config");
            }
            if (config == null || config.get_node_type () != Json.NodeType.OBJECT) {
                continue;
            }
            // в v2-конфиге model — объект {providerID, model} (не строка "pid/mid")
            var mo = config.get_object ().get_member ("model");
            if (mo == null || mo.get_node_type () != Json.NodeType.OBJECT) {
                continue;
            }
            var pid = string_member (mo.get_object (), "providerID") ?? "";
            var mid = string_member (mo.get_object (), "model") ?? "";
            if (pid == "" || mid == "") {
                continue;
            }
            return { pid, mid };
        }
        return null;
    }

    private int64 walk_model_limit (Json.Object provider_obj, string model_id) {
        var models = provider_obj.has_member ("models")
            ? provider_obj.get_member ("models") : provider_obj.get_member ("model");
        if (models == null || models.get_node_type () != Json.NodeType.OBJECT) {
            return 0;
        }
        var model_node = models.get_object ().get_member (model_id);
        if (model_node == null || model_node.get_node_type () != Json.NodeType.OBJECT) {
            return 0;
        }
        var limit = model_node.get_object ().has_member ("limit")
            ? model_node.get_object ().get_member ("limit") : null;
        if (limit == null || limit.get_node_type () != Json.NodeType.OBJECT) {
            return 0;
        }
        var ctx = limit.get_object ().get_member ("context");
        if (ctx != null && ctx.get_value_type () == typeof (int64)) {
            return ctx.get_value ().get_int64 ();
        }
        return 0;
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

    // --- история сессий и summaries ---

    // GET /api/session/{sid}/diff — изменения за ход: from — id user-сообщения,
    // чей ход диффим (по умолчанию ход самого свежего user-сообщения), to —
    // id более позднего user-сообщения, которым диапазон заканчивается.
    // context — число неизменных строк вокруг ханка; без context сервер отдаёт
    // полные файлы. Пустой список — либо в ходе не было правок, либо location
    // сессии не в VCS (для не-git каталога сервер отвечает пустым списком)
    public async Gee.ArrayList<OpenCodeDiffInfo> list_diff (string session_id,
        string? from_msg = null, string? to_msg = null, string? context = null) {
        var result = new Gee.ArrayList<OpenCodeDiffInfo> ();
        string query = "";
        if (from_msg != null && from_msg != "") {
            query += (query == "" ? "?" : "&") + "from=" + from_msg;
        }
        if (to_msg != null && to_msg != "") {
            query += (query == "" ? "?" : "&") + "to=" + to_msg;
        }
        if (context != null && context != "") {
            query += (query == "" ? "?" : "&") + "context=" + context;
        }
        var root = yield request_json ("GET", "/api/session/" + session_id + "/diff" + query, null);
        foreach (var element in data_array (root)) {
            if (element.get_node_type () != Json.NodeType.OBJECT) {
                continue;
            }
            var o = element.get_object ();
            var f = string_member (o, "file");
            if (f == null || f == "") {
                continue;
            }
            var info = new OpenCodeDiffInfo ();
            info.file = f;
            info.patch = string_member (o, "patch") ?? "";
            info.status = string_member (o, "status") ?? "";
            if (o.has_member ("additions")) {
                var n = o.get_member ("additions");
                if (n.get_value_type () == typeof (int64)) {
                    info.additions = (int) n.get_int ();
                }
            }
            if (o.has_member ("deletions")) {
                var n = o.get_member ("deletions");
                if (n.get_value_type () == typeof (int64)) {
                    info.deletions = (int) n.get_int ();
                }
            }
            info.more = o.has_member ("more");
            result.add (info);
        }
        return result;
    }

    // Один Session.Info из list_sessions/get_session (lenient)
    private OpenCodeSessionInfo? parse_session (Json.Object o) {
        var info = new OpenCodeSessionInfo ();
        info.sid = string_member (o, "id") ?? "";
        if (info.sid == "") {
            return null;
        }
        info.title = string_member (o, "title") ?? "";
        info.project_id = string_member (o, "projectID") ?? "";
        info.agent = string_member (o, "agent") ?? "";
        var model = object_member (o, "model");
        if (model != null) {
            info.model_id = string_member (model, "id") ?? "";
            info.model_provider = string_member (model, "providerID") ?? "";
        }
        var tokens = object_member (o, "tokens");
        if (tokens != null) {
            info.tok_input = int64_member (tokens, "input");
            info.tok_output = int64_member (tokens, "output");
            info.tok_reasoning = int64_member (tokens, "reasoning");
            var cache = object_member (tokens, "cache");
            if (cache != null) {
                info.tok_cache_read = int64_member (cache, "read");
                info.tok_cache_write = int64_member (cache, "write");
            }
        }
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
        return info;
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
            var info = parse_session (element.get_object ());
            if (info != null) {
                result.add (info);
            }
        }
        return result;
    }

    // GET /api/session/{sid} — актуальный Session.Info (agent — авторитетный
    // режим сессии: TUI-переключение Plan/Build может не давать события)
    public async OpenCodeSessionInfo? get_session (string session_id) {
        var root = yield request_json ("GET", "/api/session/" + session_id, null);
        if (root == null || root.get_node_type () != Json.NodeType.OBJECT) {
            return null;
        }
        var data = root.get_object ().get_member ("data");
        if (data == null || data.get_node_type () != Json.NodeType.OBJECT) {
            return null;
        }
        return parse_session (data.get_object ());
    }

    // GET /api/session/{sid}/message — история сообщений, разложенная в
    // плоский список частей в хронологическом порядке.
    // Пагинация (проверено на v2.4.5): по умолчанию эндпоинт отдаёт лишь
    // 50 сообщений (предел параметра limit — 200), страница идёт «новые
    // первыми», за старыми страницами — cursor.previous. Без обхода страниц
    // длинные сессии в чате обрезаются до последних ~50 сообщений.
    public async Gee.ArrayList<OpenCodeHistoryPart> list_messages (string session_id) {
        var msgs = new Gee.ArrayList<Json.Object> ();
        var seen = new Gee.HashSet<string> ();
        string? cursor = null;
        for (int page = 0; page < 10; page++) {
            var path = "/api/session/" + session_id + "/message?limit=200";
            if (cursor != null) {
                path += "&cursor=" + cursor;
            }
            var root = yield request_json ("GET", path, null);
            if (root == null || root.get_node_type () != Json.NodeType.OBJECT) {
                break;
            }
            var robj = root.get_object ();
            int got = 0;
            foreach (var element in data_array (root)) {
                if (element.get_node_type () != Json.NodeType.OBJECT) {
                    continue;
                }
                var m = element.get_object ();
                var mid = string_member (m, "id") ?? "";
                if (mid != "" && seen.contains (mid)) {
                    continue; // overlap страниц не ждём, но на всякий случай
                }
                if (mid != "") {
                    seen.add (mid);
                }
                msgs.add (m);
                got++;
            }
            var cnode = robj.has_member ("cursor") ? robj.get_member ("cursor") : null;
            var cobj = (cnode != null && cnode.get_node_type () == Json.NodeType.OBJECT)
                       ? cnode.get_object () : null;
            string? prev = cobj != null ? string_member (cobj, "previous") : null;
            if (got == 0 || prev == null || prev == "") {
                break;
            }
            cursor = prev;
        }
        // страница приходит «новые первыми», а parts нужны в хронологии
        var parts = new Gee.ArrayList<OpenCodeHistoryPart> ();
        int seq = 0;
        for (int idx = (int) msgs.size - 1; idx >= 0; idx--) {
            var m = msgs[idx];
            var msg_type = string_member (m, "type") ?? "";
            var msg_id = string_member (m, "id") ?? "";
            // модель сообщения: assistant несёт model{providerID,id} (проверено в дампах)
            var msg_model_obj = object_member (m, "model");
            var msg_model = msg_model_obj != null ? (string_member (msg_model_obj, "id") ?? "") : "";
            var msg_provider = msg_model_obj != null ? (string_member (msg_model_obj, "providerID") ?? "") : "";
            // токены шага: msg.tokens{input,output,reasoning,cache{read,write}}
            int64 m_tok_in = 0, m_tok_out = 0, m_tok_rea = 0, m_tok_cr = 0, m_tok_cw = 0;
            var msg_tokens_obj = object_member (m, "tokens");
            if (msg_tokens_obj != null) {
                m_tok_in = int64_member (msg_tokens_obj, "input");
                m_tok_out = int64_member (msg_tokens_obj, "output");
                m_tok_rea = int64_member (msg_tokens_obj, "reasoning");
                var cache_obj = object_member (msg_tokens_obj, "cache");
                if (cache_obj != null) {
                    m_tok_cr = int64_member (cache_obj, "read");
                    m_tok_cw = int64_member (cache_obj, "write");
                }
            }
            int64 msg_time = 0;
            int64 msg_completed = 0;
            var time = object_member (m, "time");
            if (time != null) {
                msg_time = int64_member (time, "created");
                msg_completed = int64_member (time, "completed");
                if (msg_completed == 0) {
                    msg_completed = int64_member (time, "end");
                }
            }
            switch (msg_type) {
            case "user":
                var part = new OpenCodeHistoryPart ();
                part.role = "user";
                part.text = string_member (m, "text") ?? "";
                part.msg_id = msg_id;
                part.time_created = msg_time;
                part.seq = seq++;
                // форма files[] в истории (живой GET /api/session/{sid}/message):
                // {data:<base64>, mime, name, source:{type:"uri", uri:"file:///…?start=N&end=M"}}
                // — урна с ?start=&end= сервер сохраняет как есть, значит подпись
                // вложения восстанавливается та же, что и при живой отправке
                part.attach = attach_labels (history_file_uris (m));
                parts.add (part);
                break;
            case "assistant":
                var content = m.has_member ("content") ? m.get_member ("content") : null;
                // content может быть массивом частей (проверено: reasoning/text)
                if (content != null && content.get_node_type () == Json.NodeType.ARRAY) {
                    // части этого сообщения идут подряд — отметим незакрытой только
                    // последнюю (см. пояснение после цикла)
                    int first_part = parts.size;
                    foreach (var p in content.get_array ().get_elements ()) {
                        if (p.get_node_type () != Json.NodeType.OBJECT) {
                            continue;
                        }
                        var po = p.get_object ();
                        var kind = string_member (po, "type") ?? "";
                        var hp = new OpenCodeHistoryPart ();
                        hp.msg_id = msg_id;
                        // незакрытой помечаем только ПОСЛЕДНЮЮ часть сообщения, у
                        // которого time.completed ещё не выставлен (замер mid-run):
                        // части server дописывает по порядку, поэтому незакрытой может
                        // быть только последняя, а все предыдущие уже закрыты
                        hp.in_flight = false;
                        hp.model_provider = msg_provider;
                        hp.model_id = msg_model;
                        hp.tok_input = m_tok_in;
                        hp.tok_output = m_tok_out;
                        hp.tok_reasoning = m_tok_rea;
                        hp.tok_cache_read = m_tok_cr;
                        hp.tok_cache_write = m_tok_cw;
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
                            // у reasoning-части есть time — по нему считаем
                            // «Thought for Ns» при replay (ключи lenient)
                            var rt = object_member (po, "time");
                            if (rt != null) {
                                hp.time_start = int64_member (rt, "start");
                                if (hp.time_start == 0) {
                                    hp.time_start = int64_member (rt, "created");
                                }
                                hp.time_end = int64_member (rt, "end");
                                if (hp.time_end == 0) {
                                    hp.time_end = int64_member (rt, "completed");
                                }
                            }
                            parts.add (hp);
                            break;
                        default:
                            if (kind.contains ("tool")) {
                                // Формы tool-part подтверждены живым прогоном и OpenAPI
                                // (Session.Message.Assistant.Tool): {type,id,name,executed,
                                // time,state{status,input,content[],metadata}}
                                hp.role = "tool";
                                hp.title = string_member (po, "name") ?? kind;
                                // id вызова из истории (= callID в SSE) — нужен, чтобы при
                                // входе в исполняющуюся сессию живые события того же
                                // вызова обновили ЭТУ карточку, а не создали вторую
                                hp.call_id = string_member (po, "id") ?? "";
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
                                            hp.input_text = format_input_string (in_node.get_string ());
                                        } else if (in_node.get_node_type () == Json.NodeType.OBJECT) {
                                            hp.input_text = format_input_members (in_node.get_object ());
                                        }
                                    }
                                    // вывод — текстовые части state.content[] (JSON уже
                                    // декодирован: переносы настоящие, а не экранированные)
                                    hp.output_text = join_text_content (so, "content");
                                    var err_node = so.has_member ("error") ? so.get_member ("error") : null;
                                    if (err_node != null && err_node.get_node_type () == Json.NodeType.OBJECT) {
                                        var em = string_member (err_node.get_object (), "message");
                                        if (em != null && hp.output_text == "") {
                                            hp.output_text = em;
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
                    if (msg_completed == 0 && parts.size > first_part) {
                        parts[parts.size - 1].in_flight = true;
                    } else if (msg_completed == 0) {
                        // обмен идёт, а частей в истории у сообщения ещё нет (модель
                        // сейчас размышляет: замер mid-run — reasoning пустой до
                        // закрытия части). Без метки чат не понял бы, что сессия
                        // занята, и не показал бы ни спиннер, ни заметку
                        var op = new OpenCodeHistoryPart ();
                        op.role = "open";
                        op.msg_id = msg_id;
                        op.time_created = msg_time;
                        op.seq = seq++;
                        op.in_flight = true;
                        parts.add (op);
                    }
                }
                break;
            case "compaction":
                // маркер сжатия контекста: сервер не удаляет старые сообщения
                // из истории, а «прикрывает» их этим сообщением — по нему
                // считаем окно после компакции; в чате оно заметкой.
                // Форма (проверено на стенде): {type:"compaction", reason,
                // status, summary(<текст свода>), model, tokens, cost, metadata}
                var cp = new OpenCodeHistoryPart ();
                cp.role = "compaction";
                cp.msg_id = msg_id;
                cp.title = string_member (m, "reason") ?? "";
                cp.text = string_member (m, "summary") ?? string_member (m, "text") ?? "";
                cp.tok_input = m_tok_in;
                cp.tok_output = m_tok_out;
                cp.tok_reasoning = m_tok_rea;
                cp.tok_cache_read = m_tok_cr;
                cp.tok_cache_write = m_tok_cw;
                cp.time_created = msg_time;
                cp.seq = seq++;
                parts.add (cp);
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

    // files[] user-сообщения в истории: [{data:<base64>, mime, name,
    // source:{type:"uri", uri:"file:///…?start=N&end=M"}}] (форма подтверждена
    // живым GET /api/session/{sid}/message). Вложения без source.uri (вставленные
    // в промпт текстом/байтами) в подписи не показываем: диапазона у них нет
    private static string[]? history_file_uris (Json.Object msg) {
        if (!msg.has_member ("files")
            || msg.get_member ("files").get_node_type () != Json.NodeType.ARRAY) {
            return null;
        }
        var list = new Gee.ArrayList<string> ();
        foreach (var f in msg.get_member ("files").get_array ().get_elements ()) {
            if (f.get_node_type () != Json.NodeType.OBJECT) {
                continue;
            }
            var fo = f.get_object ();
            var src = object_member (fo, "source");
            string? uri = src != null ? string_member (src, "uri") : string_member (fo, "uri");
            if (uri != null && uri != "") {
                list.add (uri);
            }
        }
        if (list.is_empty) {
            return null;
        }
        var arr = new string[list.size];
        for (int i = 0; i < list.size; i++) {
            arr[i] = list[i];
        }
        return arr;
    }

    // читаемая подпись вложений под пузырьком: file:///…/foo.vala?start=10&end=12
    // → «📎 foo.vala:10-12» (строки 1-базовые — те же, что в промпте). Одна функция
    // и на живую отправку (OpenCodeService), и на replay из истории — чтобы подпись
    // не расходилась после перезагрузки проекта
    public static string attach_labels (string[]? file_uris) {
        if (file_uris == null || file_uris.length == 0) {
            return "";
        }
        var labels = new StringBuilder ();
        foreach (var uri in file_uris) {
            if (uri == "") {
                continue;
            }
            string path = uri;
            string range = "";
            int q = path.index_of ("?");
            if (q >= 0) {
                string query = path.substring (q + 1);
                path = path.substring (0, q);
                int start = -1;
                int end = -1;
                foreach (var kv in query.split ("&")) {
                    if (kv.has_prefix ("start=")) {
                        start = int.parse (kv.substring (6));
                    } else if (kv.has_prefix ("end=")) {
                        end = int.parse (kv.substring (4));
                    }
                }
                if (start > 0) {
                    range = end >= start ? ":%d-%d".printf (start, end) : ":%d".printf (start);
                }
            }
            if (path.has_prefix ("file://")) {
                path = path.substring (7);
            }
            string? unescaped = GLib.Uri.unescape_string (path);
            string name = GLib.Path.get_basename (unescaped != null ? unescaped : path);
            if (labels.len > 0) {
                labels.append (", ");
            }
            labels.append (name + range);
        }
        if (labels.len == 0) {
            return "";
        }
        return "📎 " + labels.str;
    }

    private Gee.ArrayList<Json.Node> data_array (Json.Node? root) {
        var result = new Gee.ArrayList<Json.Node> ();
        if (root == null) {
            return result;
        }
        // некоторые ручки v2 (/api/agent, /api/command) отдают голый JSON-массив
        if (root.get_node_type () == Json.NodeType.ARRAY) {
            foreach (var node in root.get_array ().get_elements ()) {
                result.add (node);
            }
            return result;
        }
        if (root.get_node_type () != Json.NodeType.OBJECT) {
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

    private static string? string_member (Json.Object obj, string key) {
        if (!obj.has_member (key)) {
            return null;
        }
        var node = obj.get_member (key);
        if (node == null || node.get_value_type () != typeof (string)) {
            return null;
        }
        return node.get_string ();
    }

    private static Json.Object? object_member (Json.Object obj, string key) {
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

    // Название сессии (сервер сам генерирует его после первого обмена;
    // GET /api/session/{sessionID} -> data.title)
    public async string get_session_title (string session_id) {
        var root = yield request_json ("GET", "/api/session/" + session_id, null);
        if (root == null || root.get_node_type () != Json.NodeType.OBJECT) {
            return "";
        }
        var data = root.get_object ().get_member ("data");
        if (data == null || data.get_node_type () != Json.NodeType.OBJECT) {
            return "";
        }
        return string_member (data.get_object (), "title") ?? "";
    }

    // -------------------------------------------------------------------
    // Форматирование tool-аргументов/результатов (общее для live-событий
    // и истории). Статические — вызываются и из ChatModel.
    // -------------------------------------------------------------------

    // объект аргументов -> читаемый текст: строки как есть (с настоящими
    // переносами), остальное через JSON-генератор; один член — просто значение
    public static string format_input_members (Json.Object obj) {
        var names = obj.get_members ();
        if (names == null || names.length () == 0) {
            return "";
        }
        if (names.length () == 1) {
            var node = obj.get_member (names.nth_data (0));
            return node != null ? node_to_display (node) : "";
        }
        var parts = new Gee.ArrayList<string> ();
        foreach (var name in names) {
            var node = obj.get_member (name);
            if (node == null) {
                continue;
            }
            parts.add ("%s: %s".printf (name, node_to_display (node)));
        }
        return string.joinv ("\n", parts.to_array ());
    }

    // «JSON-строка аргументов» (text из input.ended) -> читаемый вид: если
    // парсится объектом — форматируем членов, иначе оставляем как есть
    public static string format_input_string (string raw) {
        var parser = new Json.Parser ();
        try {
            parser.load_from_data (raw, -1);
        } catch (Error e) {
            return raw;
        }
        var root = parser.get_root ();
        if (root == null) {
            return raw;
        }
        if (root.get_node_type () == Json.NodeType.OBJECT) {
            return format_input_members (root.get_object ());
        }
        if (root.get_value_type () == typeof (string)) {
            return root.get_string ();
        }
        return raw;
    }

    // склейка текстовых элементов массива content[] по ключу data[key];
    // JSON-декодирование даёт настоящие переносы вместо экранированных \n
    public static string join_text_content (Json.Object? data, string key) {
        if (data == null || !data.has_member (key)) {
            return "";
        }
        var node = data.get_member (key);
        if (node == null || node.get_node_type () != Json.NodeType.ARRAY) {
            return "";
        }
        var parts = new Gee.ArrayList<string> ();
        foreach (var el in node.get_array ().get_elements ()) {
            if (el.get_node_type () == Json.NodeType.OBJECT) {
                var o = el.get_object ();
                unowned Json.Node? t = o.has_member ("type") ? o.get_member ("type") : null;
                unowned Json.Node? x = o.has_member ("text") ? o.get_member ("text") : null;
                string type_str = (t != null && t.get_value_type () == typeof (string)) ? t.get_string () : "";
                string text_str = (x != null && x.get_value_type () == typeof (string)) ? x.get_string () : "";
                if (text_str != "") {
                    parts.add (type_str == "text" ? text_str : ("[" + type_str + "] " + text_str));
                }
            } else if (el.get_value_type () == typeof (string)) {
                parts.add (el.get_string ());
            }
        }
        return string.joinv ("\n", parts.to_array ());
    }

    private static string node_to_display (Json.Node node) {
        if (node.get_value_type () == typeof (string)) {
            return node.get_string ();
        }
        var gen = new Json.Generator ();
        gen.root = node;
        return gen.to_data (null) ?? "";
    }
}
