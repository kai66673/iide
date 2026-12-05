/*
 * Фасад интеграции OpenCode для окна (проекта):
 * сервер процесса, HTTP-клиент, событийный SSE-поток и модель чата.
 * Панель общается только с этим сервисом.
 */

public enum Iide.OpenCodeState {
    OFF,        // сервер не запущен
    STARTING,   // запуск / health-check в процессе
    CONNECTED,  // API доступен, можно слать промпты
    BUSY,       // идёт выполнение сессии
    FAILED      // бинарник не найден или health-check не прошёл
}

public class Iide.OpenCodeService : GLib.Object {
    private const string LOG_DOMAIN = "OPENCODE";
    private const int START_TIMEOUT_MS = 20000;
    private const string SESSION_FILE_NAME = "opencode.json"; // в каталоге .iide/

    private weak WindowSession session;
    private weak LoggerService logger;

    public OpenCodeServer server { get; private set; }
    public OpenCodeClient client { get; private set; }
    public OpenCodeEventStream event_stream { get; private set; }
    public OpenCodeChatModel chat_model { get; private set; }

    public string current_session_id { get; private set; default = ""; }

    // ID проекта от сервера (прилетает bootstrap-событием project.updated) —
    // им фильтруем глобальный список сессий; листинг отдаёт и location.directory,
    // это запасной фильтр
    public string project_id { get; private set; default = ""; }

    private bool restored_pending = false; // ждём сервер, чтобы подгрузить историю

    private OpenCodeState _state = OpenCodeState.OFF;
    public OpenCodeState state { get { return _state; } }

    public signal void state_changed (OpenCodeState state);

    public OpenCodeService (WindowSession session) {
        this.session = session;
        this.logger = session.logger_service;

        this.server = new OpenCodeServer (session);
        this.client = new OpenCodeClient (logger);
        this.event_stream = new OpenCodeEventStream (client, logger);
        this.chat_model = new OpenCodeChatModel (session);

        server.url_detected.connect ((url) => {
            verify_health.begin (url);
        });
        server.status_changed.connect ((status) => {
            switch (status) {
            case OpenCodeServerStatus.STARTING:
                set_state (OpenCodeState.STARTING);
                break;
            case OpenCodeServerStatus.READY:
                if (_state != OpenCodeState.BUSY) {
                    set_state (OpenCodeState.CONNECTED);
                }
                break;
            case OpenCodeServerStatus.FAILED:
                set_state (OpenCodeState.FAILED);
                break;
            case OpenCodeServerStatus.STOPPED:
                if (_state != OpenCodeState.FAILED) {
                    set_state (OpenCodeState.OFF);
                }
                break;
            }
        });
        server.process_exited.connect (() => {
            event_stream.stop ();
            client.clear_endpoint ();
            if (_state == OpenCodeState.BUSY) {
                chat_model.add_note (_("Сервер OpenCode завершился"));
            }
        });
        server.start_error.connect ((message) => {
            chat_model.add_note (message);
        });

        event_stream.event.connect ((type, data, source) => {
            chat_model.handle_event (type, data, source);
            switch (type) {
            case "project.updated":
                if (data != null && data.has_member ("id") &&
                    data.get_member ("id").get_value_type () == typeof (string)) {
                    var pid = data.get_string_member ("id");
                    if (pid != "" && pid != project_id) {
                        project_id = pid;
                        logger.info (LOG_DOMAIN, "ID проекта от сервера: " + pid);
                    }
                }
                break;
            case "session.execution.started":
                set_state (OpenCodeState.BUSY);
                break;
            case "session.execution.succeeded":
            case "session.execution.failed":
            case "session.execution.interrupted":
                if (_state == OpenCodeState.BUSY) {
                    set_state (OpenCodeState.CONNECTED);
                }
                break;
            }
        });

        load_persisted_session ();

        chat_model.permission_reply_requested.connect ((request_id, decision) => {
            reply_permission.begin (request_id, decision);
        });
    }

    // ---------------------------------------------------------------
    // Жизненный цикл
    // ---------------------------------------------------------------

    // Гарантирует, что API доступен. Ждёт завершения запуска (до 20 с).
    public async bool ensure_running () {
        var settings = SettingsService.get_instance ();
        if (!settings.opencode_enabled) {
            logger.info (LOG_DOMAIN, "Интеграция OpenCode отключена в настройках");
            set_state (OpenCodeState.FAILED);
            return false;
        }
        if (_state == OpenCodeState.CONNECTED || _state == OpenCodeState.BUSY) {
            return true;
        }
        yield server.start ();

        int waited = 0;
        while (server.status == OpenCodeServerStatus.STARTING && waited < START_TIMEOUT_MS) {
            yield delay_ms (200);
            waited += 200;
        }
        return _state == OpenCodeState.CONNECTED || _state == OpenCodeState.BUSY;
    }

    private async void verify_health (string url) {
        client.set_endpoint (url, server.password);
        bool ok = yield client.health_check ();
        if (ok) {
            logger.info (LOG_DOMAIN, "Health-check пройден: " + url);
            server.mark_ready ();
            event_stream.start (url);
            if (restored_pending) {
                replay_restored.begin ();
            }
        } else {
            logger.error (LOG_DOMAIN, "Health-check /api/info не прошёл");
            server.stop ();
            set_state (OpenCodeState.FAILED);
        }
    }

    public void stop_server () {
        server.stop ();
    }

    public void shutdown () {
        event_stream.stop ();
        server.stop ();
    }

    // ---------------------------------------------------------------
    // Работа с сессиями и промптами
    // ---------------------------------------------------------------

    public async void send_prompt (string text) {
        var trimmed = text.strip ();
        if (trimmed == "") {
            return;
        }
        if (!yield ensure_running ()) {
            chat_model.add_note (_("Сервер OpenCode недоступен"));
            return;
        }
        if (current_session_id == "") {
            var sid = yield client.create_session ();
            if (sid == null) {
                chat_model.add_note (_("Не удалось создать сессию"));
                return;
            }
            current_session_id = sid;
            restored_pending = false;
            chat_model.attach_session (sid);
            persist_session ();
            adopt_project_hint ();
        }
        chat_model.add_user_message (trimmed);
        set_state (OpenCodeState.BUSY);
        bool ok = yield client.send_prompt (current_session_id, trimmed);
        if (!ok) {
            // ID мог достаться от прежнего запуска opencode (сессии хранятся в
            // глобальном стораже) или оказаться валидным для другого сервера —
            // пересоздаём сессию один раз и повторяем отправку
            var fresh_sid = yield client.create_session ();
            if (fresh_sid != null) {
                current_session_id = fresh_sid;
                restored_pending = false;
                chat_model.attach_session (fresh_sid);
                persist_session ();
                adopt_project_hint ();
                ok = yield client.send_prompt (fresh_sid, trimmed);
            }
        }
        if (!ok) {
            if (_state == OpenCodeState.BUSY) {
                set_state (OpenCodeState.CONNECTED);
            }
            chat_model.add_note (_("Не удалось отправить сообщение"));
        }
    }

    public void new_conversation () {
        current_session_id = "";
        restored_pending = false;
        chat_model.new_conversation ();
        persist_session ();
    }

    // Подгрузка истории восстановленной сессии — сразу после первого
    // успешного health-check. Если к этому моменту в чате уже есть содержимое
    // (пользователь успел отправить промпт) — историю не подтираем.
    private async void replay_restored () {
        restored_pending = false;
        if (current_session_id == "") {
            return;
        }
        if (chat_model.items.n_items > 0) {
            return;
        }
        var parts = yield client.list_messages (current_session_id);
        if (chat_model.items.n_items > 0) {
            return;
        }
        if (parts.is_empty) {
            chat_model.add_note (_("История прежней сессии недоступна"));
            return;
        }
        chat_model.replay (parts);
        restore_pending_permissions (current_session_id);
    }

    // Список сессий этого проекта: сервер отдаёт глобальный список,
    // фильтруем по project_id (из события project.updated) или по
    // location.directory == корень проекта
    public async Gee.ArrayList<OpenCodeSessionInfo> list_recent_sessions () {
        var result = new Gee.ArrayList<OpenCodeSessionInfo> ();
        if (!yield ensure_running ()) {
            return result;
        }
        var all = yield client.list_sessions ();
        var root_path = session.get_project_root_path ();
        foreach (var s in all) {
            if (s.sid == "") {
                continue;
            }
            if ((project_id != "" && s.project_id == project_id) ||
                (s.location_dir != "" && s.location_dir == root_path)) {
                result.add (s);
            }
        }
        result.sort ((a, b) => {
            if (a.time_updated != b.time_updated) {
                return a.time_updated < b.time_updated ? 1 : -1;
            }
            return 0;
        });
        return result;
    }

    // Переключение на существующую сессию с подгрузкой её истории
    public async bool switch_session (string sid) {
        if (sid == "" || _state == OpenCodeState.BUSY) {
            return false;
        }
        if (!yield ensure_running ()) {
            chat_model.add_note (_("Сервер OpenCode недоступен"));
            return false;
        }
        var parts = yield client.list_messages (sid);
        restored_pending = false;
        current_session_id = sid;
        persist_session ();
        chat_model.new_conversation ();
        chat_model.attach_session (sid);
        if (parts.is_empty) {
            chat_model.add_note (_("Сообщений в этой сессии нет"));
        } else {
            chat_model.replay (parts);
        }
        restore_pending_permissions (sid);
        return true;
    }

    public async void interrupt_current () {
        if (current_session_id != "" && _state == OpenCodeState.BUSY) {
            yield client.interrupt_session (current_session_id);
        }
    }

    private async void reply_permission (string request_id, string decision) {
        if (current_session_id == "" || request_id == "") {
            return;
        }
        bool ok = yield client.reply_permission (current_session_id, request_id, decision);
        chat_model.mark_permission_replied (request_id, ok ? "sent" : "failed");
        if (!ok) {
            logger.warning (LOG_DOMAIN, "Не удалось отправить решение по разрешению " + request_id);
        }
    }

    // ---------------------------------------------------------------
    // Вспомогательные
    // ---------------------------------------------------------------

    // ---------------------------------------------------------------
    // Сохранение/восстановление: .iide/opencode.json
    // (отдельно от workspace.json — по образцу lsp.json; запись сразу при
    // смене сессии, чтобы пережить падение приложения)
    // ---------------------------------------------------------------

    private GLib.File session_state_file () {
        return session.get_iide_dir ().get_child (SESSION_FILE_NAME);
    }

    private void load_persisted_session () {
        var file = session_state_file ();
        if (!file.query_exists (null)) {
            return;
        }
        try {
            uint8[] contents;
            file.load_contents (null, out contents, null);
            var parser = new Json.Parser ();
            parser.load_from_data ((string) contents, -1);
            var root = parser.get_root ();
            if (root == null || root.get_node_type () != Json.NodeType.OBJECT) {
                return;
            }
            var obj = root.get_object ();
            var node = obj.has_member ("session_id") ? obj.get_member ("session_id") : null;
            if (node == null || node.get_value_type () != typeof (string)) {
                return;
            }
            var sid = node.get_string ();
            if (sid != null && sid != "") {
                current_session_id = sid;
                chat_model.attach_session (sid);
                restored_pending = true;
                logger.info (LOG_DOMAIN, "Восстановлена сессия из .iide/opencode.json: " + sid);
            }
        } catch (GLib.Error e) {
            logger.warning (LOG_DOMAIN, "Не удалось прочитать .iide/opencode.json: " + e.message);
        }
    }

    private void persist_session () {
        var builder = new Json.Builder ();
        builder.begin_object ();
        builder.set_member_name ("session_id");
        builder.add_string_value (current_session_id);
        builder.end_object ();
        var generator = new Json.Generator ();
        generator.root = builder.get_root ();
        var json = generator.to_data (null);

        try {
            var dir = session.get_iide_dir ();
            if (!dir.query_exists (null)) {
                dir.make_directory_with_parents (null);
            }
            session_state_file ().replace_contents (json.data, null, false, FileCreateFlags.NONE, null);
        } catch (GLib.Error e) {
            logger.warning (LOG_DOMAIN, "Не удалось записать .iide/opencode.json: " + e.message);
        }
    }

    // Незакрытые permission-запросы сессии — показываем их в чате заново
    // (сервер держит запрос до ответа, но событие permission.asked при
    // переподключении не переигрывается)
    private async void restore_pending_permissions (string sid) {
        var perms = yield client.list_permissions (sid);
        foreach (var p in perms) {
            chat_model.add_permission (p);
        }
    }

    // projectID из create_session — пригодляется, если событие project.updated
    // ещё не приходило (bootstrap-кластер сервер отдаёт не при каждом подключении)
    private void adopt_project_hint () {
        if (project_id == "" && client.project_id_hint != "") {
            project_id = client.project_id_hint;
            logger.info (LOG_DOMAIN, "ID проекта из create_session: " + project_id);
        }
    }

    private void set_state (OpenCodeState s) {
        if (_state != s) {
            _state = s;
            state_changed (s);
        }
    }

    private async void delay_ms (int ms) {
        var source = new TimeoutSource (ms);
        source.set_callback (delay_ms.callback);
        source.attach ();
        yield;
    }
}
