/*
 * Панель-инструменталка OpenCode: чат (виртуальный список айтемов) + поле
 * промпта поверх v2 API локального `opencode serve`. Расположение по умолчанию — END.
 */

// Обёртка над стилистически устаревшим статическим методом (тот же приём, что в application.vala)
[CCode (cname = "gtk_style_context_add_provider_for_display", cheader_filename = "gtk/gtk.h")]
extern void add_provider_to_display_for_opencode (Gdk.Display display, Gtk.StyleProvider provider, uint priority);

public class Iide.OpenCodePanel : BasePanel {
    private Gtk.Label status_label;
    private Gtk.Button server_button;
    private OpenCodePromptInput prompt_input;
    private OpenCodeService service;

    private static bool css_installed = false;

    public OpenCodePanel (WindowSession session) {
        base (session, "OpenCode", "chat-message-new-symbolic");
        can_maximize = true;

        service = session.opencode_service;

        var root = new Gtk.Box (Gtk.Orientation.VERTICAL, 6);
        root.set_margin_start (6);
        root.set_margin_end (6);
        root.set_margin_top (6);
        root.set_margin_bottom (6);
        root.add_css_class ("opencode-panel");

        // --- шапка: статус сервера + управление ---
        var header = new Gtk.Box (Gtk.Orientation.HORIZONTAL, 6);

        status_label = new Gtk.Label (_("OpenCode: остановлен"));
        status_label.add_css_class ("dim-label");
        status_label.ellipsize = Pango.EllipsizeMode.END;
        status_label.hexpand = true;
        status_label.xalign = 0;

        server_button = new Gtk.Button.with_label (_("Запустить"));
        server_button.clicked.connect (() => {
            if (service.state == OpenCodeState.OFF || service.state == OpenCodeState.FAILED) {
                service.ensure_running.begin ();
            } else {
                service.stop_server ();
            }
        });

        var session_button = new Gtk.Button.from_icon_name ("list-add-symbolic");
        session_button.add_css_class ("flat");
        session_button.tooltip_text = _("Новый диалог");
        session_button.clicked.connect (() => {
            service.new_conversation ();
        });

        header.append (status_label);
        header.append (server_button);
        header.append (session_button);

        // --- чат и поле ввода ---
        var chat_view = new OpenCodeChatView (service.chat_model);
        chat_view.vexpand = true;

        prompt_input = new OpenCodePromptInput ();
        prompt_input.send_requested.connect ((text) => {
            service.send_prompt.begin (text);
        });
        prompt_input.interrupt_requested.connect (() => {
            service.interrupt_current.begin ();
        });

        root.append (header);
        root.append (chat_view);
        root.append (prompt_input);

        child = root;

        install_css ();
        service.state_changed.connect (update_state);
        update_state (service.state);
    }

    public override Panel.Position initial_pos () {
        return new Panel.Position () { area = Panel.Area.END };
    }

    public override string panel_id () {
        return "OpenCodePanel";
    }

    // Фокус на поле промпта — используется при показе панели из экшена
    public void focus_prompt () {
        prompt_input.grab_focus ();
    }

    // -------------------------------------------------------------------

    private void update_state (OpenCodeState state) {
        switch (state) {
        case OpenCodeState.OFF:
            status_label.label = _("OpenCode: остановлен");
            server_button.label = _("Запустить");
            server_button.sensitive = true;
            break;
        case OpenCodeState.STARTING:
            status_label.label = _("OpenCode: запуск…");
            server_button.label = _("Остановить");
            server_button.sensitive = true;
            break;
        case OpenCodeState.CONNECTED:
            status_label.label = _("OpenCode: подключён");
            server_button.label = _("Остановить");
            server_button.sensitive = true;
            break;
        case OpenCodeState.BUSY:
            status_label.label = _("OpenCode: выполняется…");
            server_button.label = _("Остановить");
            server_button.sensitive = false;
            break;
        case OpenCodeState.FAILED:
            status_label.label = _("OpenCode: ошибка");
            server_button.label = _("Повторить запуск");
            server_button.sensitive = true;
            break;
        }
        prompt_input.busy = (state == OpenCodeState.BUSY);
    }

    private static void install_css () {
        if (css_installed) {
            return;
        }
        css_installed = true;

        var provider = new Gtk.CssProvider ();
        provider.load_from_string ("""
            .opencode-panel .chat-bubble {
                border-radius: 10px;
                padding: 8px 10px;
            }
            .opencode-panel .chat-user-bubble {
                background-color: alpha (@accent_bg_color, 0.28);
            }
            .opencode-panel .chat-assistant-bubble {
                background-color: alpha (@card_bg_color, 0.6);
                border: 1px solid alpha (@card_bg_color, 0.9);
            }
            .opencode-panel .chat-reasoning-bubble {
                background-color: alpha (@card_bg_color, 0.3);
                color: alpha (@window_fg_color, 0.65);
                font-style: italic;
            }
            .opencode-panel .chat-tool-details {
                font-size: 0.85em;
            }
            .opencode-panel .chat-tool-error > label:first-child {
                color: @error_color;
            }
        """);
        add_provider_to_display_for_opencode (
            Gdk.Display.get_default (),
            provider,
            Gtk.STYLE_PROVIDER_PRIORITY_APPLICATION
        );
    }
}
