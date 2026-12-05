/*
 * Поле ввода промпта: Enter — отправить, Shift+Enter — перевод строки.
 * Кнопка прерывания показывается только пока сессия занята.
 * Автодополнение slash-команд: при вводе "/слово" над полем показывается
 * отфильтрованный список (источник задаёт панель через set_command_source).
 */

public class Iide.OpenCodePromptInput : Gtk.Box {
    public signal void send_requested (string text);
    public signal void interrupt_requested ();

    private Gtk.TextView text_view;
    private Gtk.Button send_button;
    private bool busy_flag = false;

    private Gtk.Popover completion_popover;
    private Gtk.ListBox completion_list;
    private Gee.ArrayList<OpenCodeCommandInfo>? command_source;
    private Gee.HashMap<Gtk.ListBoxRow, string> completion_names;

    public bool busy {
        set {
            busy_flag = value;
            send_button.sensitive = !value;
        }
    }

    public OpenCodePromptInput () {
        Object (
            orientation: Gtk.Orientation.VERTICAL,
            spacing: 6
        );

        var scrolled = new Gtk.ScrolledWindow ();
        scrolled.hexpand = true;
        scrolled.hscrollbar_policy = Gtk.PolicyType.NEVER;
        scrolled.vscrollbar_policy = Gtk.PolicyType.AUTOMATIC;
        scrolled.min_content_height = 44;
        scrolled.max_content_height = 170;
        scrolled.propagate_natural_height = true;

        text_view = new Gtk.TextView ();
        text_view.wrap_mode = Gtk.WrapMode.WORD;
        text_view.left_margin = 8;
        text_view.right_margin = 8;
        text_view.top_margin = 6;
        text_view.bottom_margin = 6;
        scrolled.set_child (text_view);

        var key_controller = new Gtk.EventControllerKey ();
        key_controller.propagation_phase = Gtk.PropagationPhase.BUBBLE;
        text_view.add_controller (key_controller);
        key_controller.key_pressed.connect ((keyval, keycode, state) => {
            if (keyval == Gdk.Key.Escape) {
                if (completion_popover.visible) {
                    completion_popover.popdown ();
                    return Gdk.EVENT_STOP;
                }
                if (busy_flag) {
                    // Esc во время выполнения — прервать (тот же путь, что
                    // клик по спиннеру в шапке, но без подтверждения)
                    interrupt_requested ();
                    return Gdk.EVENT_STOP;
                }
                return Gdk.EVENT_PROPAGATE;
            }
            if (keyval == Gdk.Key.Return || keyval == Gdk.Key.KP_Enter) {
                if (completion_popover.visible) {
                    // Enter при открытом списке — подставить первую подходящую
                    var first_row = completion_list.get_row_at_index (0);
                    if (first_row != null) {
                        apply_completion (first_row);
                        return Gdk.EVENT_STOP;
                    }
                }
                if (Gdk.ModifierType.SHIFT_MASK in state) {
                    return Gdk.EVENT_PROPAGATE; // перевод строки
                }
                try_send ();
                return Gdk.EVENT_STOP;
            }
            return Gdk.EVENT_PROPAGATE;
        });

        text_view.buffer.changed.connect (() => update_completion ());

        completion_popover = new Gtk.Popover ();
        completion_popover.set_parent (this);
        completion_list = new Gtk.ListBox ();
        completion_list.add_css_class ("navigation-sidebar");
        completion_list.width_request = 320;
        completion_names = new Gee.HashMap<Gtk.ListBoxRow, string> ();
        completion_list.row_activated.connect ((row) => apply_completion (row));
        var completion_scroll = new Gtk.ScrolledWindow ();
        completion_scroll.vscrollbar_policy = Gtk.PolicyType.AUTOMATIC;
        completion_scroll.hscrollbar_policy = Gtk.PolicyType.NEVER;
        completion_scroll.max_content_height = 260;
        completion_scroll.propagate_natural_height = true;
        completion_scroll.set_child (completion_list);
        completion_popover.set_child (completion_scroll);

        // отправка — глифом в одной строке с полем (отдельной нижней строки
        // с кнопками больше нет); прерывание: Esc или спиннер в шапке панели
        send_button = new Gtk.Button.from_icon_name ("mail-send-symbolic");
        send_button.add_css_class ("flat");
        send_button.add_css_class ("suggested-action");
        send_button.tooltip_text = _("Отправить");
        send_button.valign = Gtk.Align.CENTER;
        send_button.clicked.connect (() => try_send ());

        scrolled.add_css_class ("frame");
        var input_row = new Gtk.Box (Gtk.Orientation.HORIZONTAL, 4);
        input_row.append (scrolled);
        input_row.append (send_button);
        append (input_row);
    }

    public void set_command_source (Gee.ArrayList<OpenCodeCommandInfo> source) {
        command_source = source;
    }

    public void focus_input () {
        text_view.grab_focus ();
    }

    private void try_send () {
        completion_popover.popdown ();
        var buffer = text_view.buffer;
        Gtk.TextIter start, end;
        buffer.get_bounds (out start, out end);
        var text = buffer.get_text (start, end, false);
        if (text == null || text.strip () == "") {
            return;
        }
        buffer.@delete (ref start, ref end);
        send_requested (text.strip ());
    }

    // --- автодополнение ---

    private void update_completion () {
        var buffer = text_view.buffer;
        Gtk.TextIter cur;
        buffer.get_iter_at_mark (out cur, buffer.get_insert ());
        int line = cur.get_line ();
        Gtk.TextIter line_start;
        if (!buffer.get_iter_at_line (out line_start, line)) {
            completion_popover.popdown ();
            return;
        }
        var word = buffer.get_text (line_start, cur, false);
        if (word == null || !word.has_prefix ("/") || word.contains (" ") ||
            word.contains ("\t") || command_source == null) {
            completion_popover.popdown ();
            return;
        }
        string prefix = word.substring (1).down ();
        var matches = new Gee.ArrayList<OpenCodeCommandInfo> ();
        foreach (var c in command_source) {
            if (c.name.down ().has_prefix (prefix)) {
                matches.add (c);
                if (matches.size >= 15) {
                    break;
                }
            }
        }
        clear_completion_rows ();
        if (matches.is_empty) {
            completion_popover.popdown ();
            return;
        }
        foreach (var c in matches) {
            var row = new Gtk.ListBoxRow ();
            var box = new Gtk.Box (Gtk.Orientation.HORIZONTAL, 8);
            var name = new Gtk.Label ("/" + c.name);
            name.xalign = 0;
            box.append (name);
            if (c.description != "") {
                var desc = new Gtk.Label (c.description);
                desc.xalign = 0;
                desc.ellipsize = Pango.EllipsizeMode.END;
                desc.add_css_class ("dim-label");
                box.append (desc);
            }
            row.set_child (box);
            completion_names[row] = c.name;
            completion_list.append (row);
        }
        completion_popover.popup ();
    }

    private void clear_completion_rows () {
        var r = completion_list.get_first_child ();
        while (r != null) {
            var next = r.get_next_sibling ();
            if (r is Gtk.ListBoxRow) {
                completion_names.unset ((Gtk.ListBoxRow) r);
            }
            completion_list.remove (r);
            r = next;
        }
    }

    private void apply_completion (Gtk.ListBoxRow row) {
        var name = completion_names[row];
        if (name == null) {
            return;
        }
        completion_popover.popdown ();
        var buffer = text_view.buffer;
        Gtk.TextIter cur;
        buffer.get_iter_at_mark (out cur, buffer.get_insert ());
        int line = cur.get_line ();
        Gtk.TextIter line_start;
        if (!buffer.get_iter_at_line (out line_start, line)) {
            return;
        }
        buffer.delete (ref line_start, ref cur);
        Gtk.TextIter insert_at;
        buffer.get_iter_at_line (out insert_at, line);
        buffer.insert (ref insert_at, "/" + name + " ", -1);
        text_view.grab_focus ();
    }
}
