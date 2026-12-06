/*
 * Долгоживущее подписочное соединение GET /api/event (SSE) на opencode-сервер.
 * Формат потока (проверено на v2.4.5): кадры "data: {json}", comment-строки
 * ": heartbeat" между ними, первый кадр — type "server.connected".
 * Обрыв соединения переподключается автоматически с экспоненциальным backoff.
 */

public class Iide.OpenCodeEventStream : GLib.Object {
    private const string LOG_DOMAIN = "OPENCODE-EVENT";
    private const int MAX_BACKOFF_MS = 8000;

    private weak OpenCodeClient client;
    private weak LoggerService logger;

    private Soup.Session? current_http = null;
    private string base_url = "";
    private bool running = false;

    // location_dir — location.directory кадра (к какому проекту относится событие).
    // Общий сервис вещает на все проекты сразу, поэтому фильтровать по сессии
    // недостаточно: нужно и сравнение локации с корнем окна (см. OpenCodeService).
    // Пустая строка — в кадра нет location
    public signal void event (string type, Json.Object? data, string source,
                              string location_dir);
    public signal void connection_changed (bool connected);

    public OpenCodeEventStream (OpenCodeClient client, LoggerService logger) {
        this.client = client;
        this.logger = logger;
    }

    public void start (string base_url) {
        if (running) {
            return;
        }
        this.base_url = base_url;
        running = true;
        run.begin ();
    }

    public void stop () {
        running = false;
        var http = current_http;
        current_http = null;
        if (http != null) {
            // прерывает блокирующий send/read — цикл выхода завершится по флагу running
            http.abort ();
        }
    }

    private async void run () {
        int backoff_ms = 500;
        while (running) {
            var http = new Soup.Session ();
            http.timeout = 0; // SSE: без таймаута, heartbeat пингует сервер
            this.current_http = http;

            var msg = new Soup.Message ("GET", base_url + "/api/event");
            client.apply_auth (msg);
            msg.get_request_headers ().append ("accept", "text/event-stream");

            try {
                var ins = yield http.send_async (msg, Priority.DEFAULT, null);
                var din = new DataInputStream (ins);
                logger.info (LOG_DOMAIN, "Событийный поток подключён");
                connection_changed (true);
                backoff_ms = 500;

                size_t len;
                string? line = null;
                while (running && (line = yield din.read_line_utf8_async (Priority.DEFAULT, null, out len)) != null) {
                    if (line.has_prefix ("data:")) {
                        handle_data_line (line.substring (5).strip ());
                    }
                    // строки ": heartbeat" и пустые строки — служебные, игнорируем
                }
                connection_changed (false);
            } catch (GLib.Error e) {
                if (running) {
                    logger.warning (LOG_DOMAIN, "Событийный поток оборвался: " + e.message);
                    connection_changed (false);
                }
            }

            if (!running) {
                break;
            }
            yield delay_ms (backoff_ms);
            if (running) {
                backoff_ms = int.min (backoff_ms * 2, MAX_BACKOFF_MS);
            }
        }
        current_http = null;
    }

    private void handle_data_line (string payload) {
        if (payload == "") {
            return;
        }
        try {
            var parser = new Json.Parser ();
            parser.load_from_data (payload, -1);
            var root = parser.get_root ();
            if (root == null || root.get_node_type () != Json.NodeType.OBJECT) {
                return;
            }
            var raw = root.get_object ();
            if (!raw.has_member ("type") || raw.get_member ("type").get_value_type () != typeof (string)) {
                return;
            }
            string type = raw.get_string_member ("type");
            Json.Object? data = null;
            if (raw.has_member ("data") && raw.get_member ("data").get_node_type () == Json.NodeType.OBJECT) {
                data = raw.get_member ("data").get_object ();
            }
            event (type, data, payload, event_location_dir (raw));
        } catch (GLib.Error e) {
            logger.debug (LOG_DOMAIN, "Не удалось разобрать кадровый JSON: " + e.message);
        }
    }

    // location.directory кадра — корень проекта, к которому относится событие
    private static string event_location_dir (Json.Object raw) {
        if (!raw.has_member ("location")
            || raw.get_member ("location").get_node_type () != Json.NodeType.OBJECT) {
            return "";
        }
        var loc = raw.get_member ("location").get_object ();
        if (!loc.has_member ("directory")
            || loc.get_member ("directory").get_value_type () != typeof (string)) {
            return "";
        }
        return loc.get_string_member ("directory");
    }

    private async void delay_ms (int ms) {
        var source = new TimeoutSource (ms);
        source.set_callback (delay_ms.callback);
        source.attach ();
        yield;
    }
}
