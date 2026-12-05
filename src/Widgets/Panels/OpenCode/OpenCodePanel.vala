/*
 * Панель-инструменталка OpenCode: чат (виртуальный список айтемов) + поле
 * промпта поверх v2 API локального `opencode serve`. Расположение по умолчанию — END.
 */

// Обёртка над стилистически устаревшим статическим методом (тот же приём, что в application.vala)
[CCode (cname = "gtk_style_context_add_provider_for_display", cheader_filename = "gtk/gtk.h")]
extern void add_provider_to_display_for_opencode (Gdk.Display display, Gtk.StyleProvider provider, uint priority);

public class Iide.OpenCodePanel : BasePanel {
    private Gtk.Label status_label;
    private Gtk.Label session_title_label;
    private Gtk.Button server_button;
    private Gtk.MenuButton agent_button;
    private Gtk.Popover agent_popover;
    private Gtk.Box agent_pop_body;
    private Gtk.Label context_label;
    private Gtk.ProgressBar context_bar;
    private Gtk.Box context_box;
    private Gtk.MenuButton history_button;
    private Gtk.Popover history_popover;
    private Gtk.Box history_body;
    private Gee.HashMap<Gtk.ListBoxRow, string> history_row_sids;
    private OpenCodePromptInput prompt_input;
    private OpenCodeService service;

    private static bool css_installed = false;

    public OpenCodePanel (WindowSession session) {
        base (session, "OpenCode", "chat-message-new-symbolic");
        can_maximize = true;
        history_row_sids = new Gee.HashMap<Gtk.ListBoxRow, string> ();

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

        // название текущей сессии (генерируется сервером) — в шапке, чтобы
        // было видно, с каким диалогом работаешь
        session_title_label = new Gtk.Label ("");
        session_title_label.ellipsize = Pango.EllipsizeMode.END;
        session_title_label.add_css_class ("dim-label");
        session_title_label.hexpand = true;
        session_title_label.visible = false;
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

        // режим (агент): build/plan — POST /api/session/{sid}/agent
        agent_button = new Gtk.MenuButton ();
        agent_button.add_css_class ("flat");
        agent_button.tooltip_text = _("Режим (агент)");
        agent_button.label = service.agent_display ();
        agent_popover = new Gtk.Popover ();
        // set_parent здесь не нужен: MenuButton.popover = … сам делает popover
        // своим ребёнком (двойной set_parent → Gtk-CRITICAL gtk_widget_set_parent)
        agent_pop_body = new Gtk.Box (Gtk.Orientation.VERTICAL, 2);
        agent_pop_body.margin_top = 4;
        agent_pop_body.margin_bottom = 4;
        agent_pop_body.margin_start = 4;
        agent_pop_body.margin_end = 4;
        agent_popover.set_child (agent_pop_body);
        agent_button.popover = agent_popover;
        agent_button.notify.connect ((pspec) => {
            if (pspec.name == "active" && agent_button.active) {
                populate_agents ();
            }
        });

        // История сессий: список проектовых сессий opencode (включая созданные
        // снаружи — через TUI/CLI), клик по строке — переключение с replay
        history_button = new Gtk.MenuButton ();
        history_button.icon_name = "document-open-recent-symbolic";
        history_button.add_css_class ("flat");
        history_button.tooltip_text = _("История сессий");
        history_popover = new Gtk.Popover ();
        // (set_parent не нужен — см. про agent_popover)
        history_body = new Gtk.Box (Gtk.Orientation.VERTICAL, 4);
        history_body.width_request = 360;
        history_body.margin_top = 6;
        history_body.margin_bottom = 6;
        history_body.margin_start = 6;
        history_body.margin_end = 6;
        history_popover.set_child (history_body);
        history_button.popover = history_popover;
        // MenuButton::activate при кастомном popover не срабатывает (он про
        // menu-модель) — ловим момент открытия по active
        history_button.notify.connect ((pspec) => {
            if (pspec.name == "active" && history_button.active) {
                populate_history.begin ();
            }
        });
        history_popover.closed.connect (() => {
            clear_history_body ();
        });
        history_row_sids.clear ();

        header.append (status_label);
        header.append (session_title_label);
        header.append (agent_button);
        header.append (server_button);
        header.append (session_button);
        header.append (history_button);

        // строка статистики контекстного окна (между чатом и полем ввода):
        // мини-прогресс + текст «использовано / лимит (%, доступно …)»
        context_label = new Gtk.Label ("");
        context_label.xalign = 0;
        context_label.add_css_class ("dim-label");
        context_label.add_css_class ("caption");
        context_bar = new Gtk.ProgressBar ();
        context_bar.width_request = 90;
        context_bar.add_css_class ("compact-progress");
        context_box = new Gtk.Box (Gtk.Orientation.HORIZONTAL, 8);
        context_box.margin_start = 6;
        context_box.margin_end = 6;
        context_box.append (context_bar);
        context_box.append (context_label);
        context_box.visible = false;

        // название сессии в шапке
        service.session_title_changed.connect ((title) => {
            session_title_label.label = title;
            session_title_label.visible = title != "";
            session_title_label.tooltip_text = service.current_session_id;
        });
        if (service.current_session_title != "") {
            session_title_label.label = service.current_session_title;
            session_title_label.visible = true;
        }

        // --- чат и поле ввода ---
        var chat_view = new OpenCodeChatView (service.chat_model);
        chat_view.vexpand = true;

        prompt_input = new OpenCodePromptInput ();
        prompt_input.send_requested.connect ((text) => {
            if (text.has_prefix ("/")) {
                service.run_slash_command.begin (text);
            } else {
                service.send_prompt.begin (text);
            }
        });
        prompt_input.interrupt_requested.connect (() => {
            service.interrupt_current.begin ();
        });

        // «мяч на стороне пользователя»: опрос question или разрешение
        service.attention_changed.connect (() => {
            update_state (service.state);
        });

        // статистика контекста, режимы, источник для автодополнения команд
        service.context_stats_changed.connect (update_context_label);
        service.agents_changed.connect (() => {
            agent_button.label = service.agent_display ();
        });
        service.commands_changed.connect (() => {
            prompt_input.set_command_source (service.all_commands ());
        });
        prompt_input.set_command_source (service.all_commands ());
        update_context_label ();

        root.append (header);
        root.append (chat_view);
        root.append (context_box);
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
    // История сессий
    // -------------------------------------------------------------------

    private void clear_history_body () {
        var child = history_body.get_first_child ();
        while (child != null) {
            var next = child.get_next_sibling ();
            history_body.remove (child);
            child = next;
        }
        history_row_sids.clear ();
    }

    private async void populate_history () {
        clear_history_body ();

        var loading = new Gtk.Label (_("Загрузка сессий…"));
        loading.margin_top = 6;
        loading.margin_bottom = 6;
        loading.add_css_class ("dim-label");
        history_body.append (loading);

        var sessions = yield service.list_recent_sessions ();

        // пока грузили, по popover могли кликнуть повторно — перечитываем тело
        if (history_body.get_first_child () != loading) {
            return;
        }
        clear_history_body ();

        if (sessions.is_empty) {
            var empty = new Gtk.Label (_("Нет сессий для этого проекта"));
            empty.margin_top = 6;
            empty.margin_bottom = 6;
            empty.add_css_class ("dim-label");
            history_body.append (empty);
            return;
        }

        var list = new Gtk.ListBox ();
        list.add_css_class ("flat");
        list.row_activated.connect ((row) => {
            var sid = history_row_sids.get (row);
            if (sid == null) {
                return;
            }
            history_button.popover.popdown ();
            service.switch_session.begin (sid);
        });

        // группы: сначала сессии этого проекта, затем прочие (с пометкой и
        // каталогом — серверный листинг глобальный)
        list_holder = list;
        int shown_project = 0;
        int shown_other = 0;
        bool in_other_group = false;
        bool other_started = false;
        foreach (var s in sessions) {
            if (s.in_project) {
                if (shown_project >= 25) {
                    continue;
                }
                shown_project++;
            } else {
                if (!in_other_group) {
                    in_other_group = true;
                }
                if (!other_started && shown_other == 0) {
                    append_history_caption (_("Другие проекты"));
                    other_started = true;
                }
                if (shown_other >= 15) {
                    continue;
                }
                shown_other++;
            }

            var row = new Gtk.ListBoxRow ();
            var box = new Gtk.Box (Gtk.Orientation.HORIZONTAL, 8);

            var title_text = s.title != "" ? s.title : _("без названия");
            if (s.sid == service.current_session_id) {
                title_text = "✓ " + title_text;
            }
            if (!s.in_project && s.location_dir != "") {
                title_text += "  [" + GLib.Path.get_basename (s.location_dir) + "]";
            }
            var title = new Gtk.Label (title_text);
            title.ellipsize = Pango.EllipsizeMode.END;
            title.max_width_chars = 36;
            title.hexpand = true;
            title.xalign = 0;
            if (!s.in_project) {
                title.add_css_class ("dim-label");
            }

            var when = new Gtk.Label ("");
            if (s.time_updated > 0) {
                // время от сервера — в миллисекундах
                var dt = new DateTime.from_unix_local (s.time_updated / 1000);
                when.label = dt != null ? dt.format ("%d.%m %H:%M") : "";
            }
            when.add_css_class ("dim-label");
            var tip = "";
            if (s.cost > 0) {
                tip = _("стоимость $%.4f").printf (s.cost);
            }
            if (!s.in_project && s.location_dir != "") {
                tip += (tip != "" ? "\n" : "") + s.location_dir;
            }
            if (tip != "") {
                when.tooltip_text = tip;
            }

            box.append (title);
            box.append (when);
            row.child = box;
            list.append (row);
            history_row_sids.set (row, s.sid);
        }

        var scroller = new Gtk.ScrolledWindow ();
        scroller.max_content_height = 420;
        scroller.propagate_natural_height = true;
        scroller.set_child (list);
        history_body.append (scroller);
    }

    // заголовок группы в списке сессий
    private void append_history_caption (string text) {
        var cap = new Gtk.Label (text);
        cap.xalign = 0;
        cap.add_css_class ("dim-label");
        cap.add_css_class ("caption-heading");
        cap.margin_top = 4;
        cap.margin_start = 2;
        if (list_holder == null) {
            return;
        }
        list_holder.append (cap);
    }

    private Gtk.ListBox? list_holder;

    // -------------------------------------------------------------------
    // Режимы (агенты) и контекстная строка
    // -------------------------------------------------------------------

    private void populate_agents () {
        var child = agent_pop_body.get_first_child ();
        while (child != null) {
            var next = child.get_next_sibling ();
            agent_pop_body.remove (child);
            child = next;
        }
        var agents = service.agents;
        if (agents.is_empty) {
            var lbl = new Gtk.Label (_("Режимы ещё не загружены"));
            lbl.add_css_class ("dim-label");
            agent_pop_body.append (lbl);
            return;
        }
        foreach (var a in agents) {
            var btn = new Gtk.Button ();
            btn.add_css_class ("flat");
            var box = new Gtk.Box (Gtk.Orientation.HORIZONTAL, 8);
            var name = new Gtk.Label (a.id == service.current_agent ? "✓ " + a.name : a.name);
            name.xalign = 0;
            box.append (name);
            if (a.description != "") {
                var desc = new Gtk.Label (a.description);
                desc.ellipsize = Pango.EllipsizeMode.END;
                desc.max_width_chars = 30;
                desc.add_css_class ("dim-label");
                box.append (desc);
            }
            btn.set_child (box);
            unowned string aid = a.id;
            btn.clicked.connect (() => {
                agent_popover.popdown ();
                service.set_agent.begin (aid);
            });
            agent_pop_body.append (btn);
        }
    }

    private void update_context_label () {
        if (service.context_used <= 0 && service.context_limit <= 0) {
            context_box.visible = false;
            return;
        }
        double frac = 0.0;
        var s = _("Контекст") + ": " + format_token_count (service.context_used);
        if (service.context_limit > 0) {
            int pct = (int) (service.context_used * 100 / service.context_limit);
            int64 free = service.context_limit - service.context_used;
            frac = (double) service.context_used / (double) service.context_limit;
            s += " / " + format_token_count (service.context_limit);
            s += " (%d%%, ".printf (pct);
            s += free >= 0 ? _("доступно ") + format_token_count (free)
                           : _("превышение ") + format_token_count (-free);
            s += ")";
        } else {
            s += " / " + _("лимит неизвестен");
        }
        s += " · " + _("всего за сессию") + ": " + format_token_count (service.session_tok_total);
        s += " · " + _("стоимость") + " $%.4f".printf (service.session_cost);
        context_label.label = s;
        context_bar.fraction = frac < 0.0 ? 0.0 : (frac > 1.0 ? 1.0 : frac);
        if (frac >= 0.9) {
            context_bar.add_css_class ("error-bar");
        } else if (frac >= 0.7) {
            context_bar.add_css_class ("warning-bar");
        } else {
            context_bar.remove_css_class ("error-bar");
            context_bar.remove_css_class ("warning-bar");
        }
        var tip = _("последний шаг модели — вход: %lld, кэш: %lld, размышл: %lld, выход: %lld").printf (
            service.tok_input, service.tok_cache_read, service.tok_reasoning, service.tok_output);
        tip += "\n" + _("размер окна = вход + кэш-чтение + рассуждение последнего шага;");
        tip += " " + _("лимит — из конфига модели");
        context_label.tooltip_text = tip;
        context_box.visible = true;
    }

    private static string format_token_count (int64 n) {
        if (n >= 1000000) {
            return "%.1fM".printf (n / 1000000.0);
        }
        if (n >= 1000) {
            return "%.1fk".printf (n / 1000.0);
        }
        return "%lld".printf (n);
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

        // если сервер ждёт ответа (вопрос question / разрешение) — заметно
        // прямо в статусе, иначе карточка опроса может уехать за край экрана
        if (service.awaiting_user && state == OpenCodeState.BUSY) {
            status_label.label = status_label.label + " · " + _("⌛ ждёт твой ответ");
            status_label.add_css_class ("chat-awaiting");
        } else {
            status_label.remove_css_class ("chat-awaiting");
        }
    }

    private static void install_css () {
        if (css_installed) {
            return;
        }
        css_installed = true;

        var provider = new Gtk.CssProvider ();
        /* GTK4 требует перед открывающей скобкой функции не ставить пробел:
           alpha (@x, 0.3) парсер отбрасывает вместе с правилом (молча, только
           warning в логе) — поэтому подложки карточек раньше не появлялись */
        provider.load_from_string ("""
            .opencode-panel .chat-bubble {
                border-radius: 10px;
                padding: 8px 10px;
            }
            .opencode-panel .chat-user-bubble {
                background-color: alpha(@accent_bg_color, 0.28);
            }
            .opencode-panel .chat-assistant-bubble {
                background-color: alpha(@card_bg_color, 0.6);
                border: 1px solid alpha(@card_bg_color, 0.9);
            }
            .opencode-panel .chat-reasoning-bubble {
                background-color: alpha(@card_bg_color, 0.3);
                color: alpha(@window_fg_color, 0.65);
                font-style: italic;
            }
            .opencode-panel .chat-tool-details {
                font-size: 0.85em;
            }
            .opencode-panel .chat-tool-error > label:first-child {
                color: @error_color;
            }
            .opencode-panel .chat-permission {
                border: 1px solid alpha(@warning_color, 0.5);
                border-radius: 8px;
                padding: 8px 10px;
            }
            .opencode-panel .chat-form {
                border: 1px solid alpha(@accent_color, 0.55);
            }
            .opencode-panel label.chat-awaiting {
                color: @warning_color;
                font-weight: bold;
            }
            .opencode-panel .chat-md-code {
                font-family: monospace;
                background-color: alpha(@accent_color, 0.08);
                border: 1px solid alpha(@accent_color, 0.16);
                border-radius: 6px;
                padding: 6px 8px;
            }
            .opencode-panel progressbar.compact-progress {
                margin-top: 4px;
                margin-bottom: 4px;
            }
            .opencode-panel progressbar.compact-progress progress {
                min-height: 4px;
                border-radius: 3px;
            }
            .opencode-panel progressbar.compact-progress trough {
                min-height: 4px;
                border-radius: 3px;
            }
        """);
        add_provider_to_display_for_opencode (
            Gdk.Display.get_default (),
            provider,
            Gtk.STYLE_PROVIDER_PRIORITY_APPLICATION
        );
    }
}
