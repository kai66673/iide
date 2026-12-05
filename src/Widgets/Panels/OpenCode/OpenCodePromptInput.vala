/*
 * Поле ввода промпта: Enter — отправить, Shift+Enter — перевод строки.
 * Кнопка прерывания показывается только пока сессия занята.
 */

public class Iide.OpenCodePromptInput : Gtk.Box {
    public signal void send_requested (string text);
    public signal void interrupt_requested ();

    private Gtk.TextView text_view;
    private Gtk.Button send_button;
    private Gtk.Button interrupt_button;

    public bool busy {
        set {
            send_button.sensitive = !value;
            interrupt_button.visible = value;
            interrupt_button.sensitive = value;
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
            if (keyval == Gdk.Key.Return || keyval == Gdk.Key.KP_Enter) {
                if (Gdk.ModifierType.SHIFT_MASK in state) {
                    return Gdk.EVENT_PROPAGATE; // перевод строки
                }
                try_send ();
                return Gdk.EVENT_STOP;
            }
            return Gdk.EVENT_PROPAGATE;
        });

        send_button = new Gtk.Button.with_label (_("Отправить"));
        send_button.add_css_class ("suggested-action");
        send_button.clicked.connect (() => try_send ());

        interrupt_button = new Gtk.Button.from_icon_name ("media-playback-stop-symbolic");
        interrupt_button.add_css_class ("flat");
        interrupt_button.visible = false;
        interrupt_button.sensitive = false;
        interrupt_button.clicked.connect (() => interrupt_requested ());

        var spacer = new Gtk.Box (Gtk.Orientation.HORIZONTAL, 0);
        spacer.hexpand = true;

        var actions = new Gtk.Box (Gtk.Orientation.HORIZONTAL, 6);
        actions.append (interrupt_button);
        actions.append (spacer);
        actions.append (send_button);

        append (scrolled);
        append (actions);
    }

    public void focus_input () {
        text_view.grab_focus ();
    }

    private void try_send () {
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
}
