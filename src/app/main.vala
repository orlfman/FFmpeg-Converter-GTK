using Gtk;
using Adw;
using GLib;

// ═══════════════════════════════════════════════════════════════════════════════
//  ActiveOperation — Tracks the primary operation MainWindow launched
//
//  Conversion, trim, subtitle extract, and subtitle apply runs are tracked
//  explicitly so cancel dispatch and close protection stay consistent across
//  all long-running operations.
// ═══════════════════════════════════════════════════════════════════════════════

private enum ActiveOperation {
    IDLE,
    CONVERTING,
    BULK_CONVERTING,
    TRIMMING,
    COMBINING,
    SUBTITLE_EXTRACT,
    SUBTITLE_APPLY,
    AUDIO_EXTRACT,
    AUDIO_REMOVE,
    AUDIO_ADD,
    AUDIO_REORDER
}

private enum AudioCopyUnknownPreflightResult {
    PROCEED,
    BLOCK,
    CANCELLED
}

#if !BULK_PLAYBACK_TEST_BUILD
private bool stale_managed_temp_cleanup_started = false;
#endif

private class MainWindowToastFolderBinding : Object {
    public string folder_path = "";

    public void on_button_clicked () {
        try {
            var folder = File.new_for_path (folder_path);
            AppInfo.launch_default_for_uri (folder.get_uri (), null);
        } catch (Error e) {
            warning ("Failed to open folder: %s", e.message);
        }
    }
}

// ═══════════════════════════════════════════════════════════════════════════════
//  MainWindow — Application window layout and user action handlers
// ═══════════════════════════════════════════════════════════════════════════════

private class BulkPlaybackFeedback : Object {
    private WeakRef window;
    public BulkPlaybackFeedback (MainWindow window) { this.window = WeakRef (window); }
    public void report (string message) {
        var target = window.get () as MainWindow;
        if (target != null && target.get_visible ()) target.report_bulk_playback_error (message);
    }
}

public class MainWindow : Adw.ApplicationWindow, IOperationStateSource {
    internal void report_bulk_playback_error (string message) {
        toast_overlay.add_toast (new Adw.Toast ("Could not play video: " + message));
    }
    private FilePickers file_pickers;
    private SvtAv1Tab svt_tab;
    private X265Tab x265_tab;
    private X264Tab x264_tab;
    private Vp9Tab vp9_tab;
    private InformationTab info_tab;
    private StatusArea status_area;
    private Converter converter;
    private BulkConversionController bulk_controller;
    private Box bulk_box;
    private Label bulk_summary;
    private ListView bulk_list;
    private BulkPlaybackModel bulk_playback = new BulkPlaybackModel ();
    private BulkPlaybackDialog? bulk_playback_dialog;
    private Button bulk_rescan;
    private Label bulk_destination;
    private Cancellable? bulk_preview_cancel = null;
    private uint bulk_preview_generation = 0;
    private Button cancel_button;
    private Button convert_button;
    private ConsoleTab console_tab;
    private GeneralTab general_tab;
    private TrimTab trim_tab;
    private AudioTab audio_tab;
    private SubtitlesTab subtitles_tab;
    private Adw.ViewStack view_stack;
    private HamburgerMenu hamburger;
    private Adw.ToastOverlay toast_overlay;
    private GenericArray<MainWindowToastFolderBinding> toast_folder_bindings =
        new GenericArray<MainWindowToastFolderBinding> ();

    // Prevent GC from collecting the controller
    private AppController controller;

    // Explicit operation tracking for clean cancel dispatch
    private ActiveOperation current_operation = ActiveOperation.IDLE;
    private uint64 active_operation_id = 0;
    private uint64 next_operation_id = 1;
    private bool operation_launch_pending = false;
    private Adw.AlertDialog? active_preflight_dialog = null;
    private Cancellable? active_preflight_dialog_cancellable = null;
    private Cancellable? active_preflight_probe_cancellable = null;

    // Queued auto-convert: if Smart Optimizer finishes while another operation
    // is running, remember the codec so we can start conversion when idle.
    private string? pending_auto_convert_codec = null;

    // Cache the probed source bit depth for the current input path so
    // repeated convert attempts do not re-run ffprobe unnecessarily.
    private ConversionUtils.CachedFileProbe<int> cached_input_bit_depth =
        new ConversionUtils.CachedFileProbe<int> ();

    // Smart Optimizer runs concurrently with other operations (it's analysis,
    // not output encoding), so it's tracked separately from ActiveOperation.
    private bool smart_optimizer_active = false;
    private bool close_after_cancellation = false;

    // Combine window (lazy-created from hamburger menu action)
    private CombineWindow? combine_window = null;

    // Collage window (lazy-created from hamburger menu action)
    private CollageWindow? collage_window = null;

    // Guard against re-entrant close_request during the confirmation dialog
    private bool close_dialog_open = false;

    public MainWindow (Adw.Application app) {
        Object (application: app);

        set_title (AppIdentity.WINDOW_TITLE);
        set_default_size (1280, 720);
        set_size_request (640, 520);

        create_components ();
        build_layout ();

        controller = new AppController (
            file_pickers, general_tab,
            svt_tab, x265_tab, x264_tab, vp9_tab,
            info_tab, console_tab, trim_tab,
            audio_tab, subtitles_tab,
            converter, hamburger,
            cancel_button, status_area,
            view_stack
        );

        bulk_controller = new BulkConversionController (status_area, console_tab, general_tab);
        watch_bulk_edits (general_tab);
        watch_bulk_edits (x264_tab);
        watch_bulk_edits (x265_tab);
        watch_bulk_edits (vp9_tab);
        watch_bulk_edits (svt_tab);
        file_pickers.set_input_admission (() => {
            return is_effectively_idle () && combine_window == null && collage_window == null
                && !general_tab.is_source_detection_active ();
        });
        controller.set_optimizer_admission (() => {
            return can_start_primary_operation () && combine_window == null;
        });
        general_tab.source_detection_activity_changed.connect (update_convert_sensitivity);
        file_pickers.input_selection_changed.connect (on_input_source_changed);
        file_pickers.output_entry.changed.connect (() => {
            if (file_pickers.kind == InputSourceKind.FOLDER && is_effectively_idle ())
                preview_bulk_folder.begin ();
        });
        controller.folder_optimizer_requested.connect ((codec, auto_convert) => {
            start_bulk (codec, auto_convert, true);
        });
        bulk_controller.queue_replaced.connect (() => { render_bulk_items (bulk_controller.items); });
        bulk_controller.item_changed.connect (bulk_playback.update);
        bulk_playback.changed.connect (update_bulk_summary);
        bulk_playback.reset.connect (() => { close_bulk_playback (); });
        hamburger.bulk_playback_requested.connect (show_bulk_playback);
        // A row whose file check failed stays unavailable until someone looks
        // again; returning to the window is when a missing file is most
        // likely to have been put back.
        notify["is-active"].connect (() => {
            if (is_active && file_pickers.kind == InputSourceKind.FOLDER)
                bulk_playback.recheck_unavailable.begin ();
        });
        bulk_controller.output_ready.connect ((result) => { controller.apply_operation_output (result); });
        bulk_controller.finished.connect ((operation_id) => {
            if (complete_tracked_operation (ActiveOperation.BULK_CONVERTING, operation_id, false)) {
                set_bulk_controls_locked (false);
                update_bulk_summary ();
                maybe_finish_close_after_cancellation ();
            }
        });

        // Smart Optimizer lifecycle: enable cancel button while running.
        // Tracked separately from ActiveOperation, but it still blocks
        // starting primary operations through is_effectively_idle().
        controller.smart_optimizer_running.connect ((running) => {
            smart_optimizer_active = running;
            if (!running) HeapTrim.request (true);

            // Auto-convert now queues while optimization is active, so drain
            // it as soon as the optimizer returns to an effectively idle state.
            if (!running) {
                drain_pending_auto_convert ();
            }

            update_cancel_button_state ();
            update_convert_sensitivity ();
            operation_state_changed (is_effectively_idle ());
            maybe_finish_close_after_cancellation ();
        });

        // Auto-convert: Smart Optimizer requests conversion start.
        // Ensure the correct codec tab is visible (user may have switched
        // tabs while the optimizer was analyzing).  If another operation is
        // still running, queue the codec so conversion starts when idle.
        controller.auto_convert_requested.connect ((codec) => {
            if (can_start_primary_operation ()) {
                view_stack.set_visible_child_name (codec);
                on_convert_clicked ();
            } else {
                pending_auto_convert_codec = codec;
                status_area.set_status ("Auto-convert queued for %s — waiting for current operation…".printf (codec.up ()),
                    StatusIcon.WAITING_ICON, StatusIcon.WAITING_CSS);
            }
        });

        // Reset operation state only for the specific run MainWindow started.
        // AppController separately handles output-info and output actions.
        converter.conversion_succeeded.connect ((operation_id, output_result) => {
            if (!complete_tracked_operation (
                    ActiveOperation.CONVERTING, operation_id, true)) {
                return;
            }

            post_success_toast ("Conversion complete", output_result);
            maybe_finish_close_after_cancellation ();
        });
        converter.conversion_failed.connect ((operation_id) => {
            complete_tracked_operation_with_close (
                ActiveOperation.CONVERTING, operation_id, true);
        });
        converter.conversion_cancelled.connect ((operation_id, cancel_message) => {
            if (!complete_tracked_operation_with_close (
                    ActiveOperation.CONVERTING, operation_id, true)) {
                return;
            }

            status_area.set_status (
                @"Conversion cancelled.\n$cancel_message",
                StatusIcon.CANCELLED_ICON,
                StatusIcon.CANCELLED_CSS
            );
        });
        trim_tab.trim_succeeded.connect ((operation_id, output_result) => {
            if (!complete_tracked_operation (
                    ActiveOperation.TRIMMING, operation_id, true)) {
                return;
            }

            post_success_toast ("Export complete", output_result);
            maybe_finish_close_after_cancellation ();
        });
        trim_tab.trim_failed.connect ((operation_id) => {
            complete_tracked_operation_with_close (
                ActiveOperation.TRIMMING, operation_id, true);
        });
        trim_tab.trim_cancelled.connect ((operation_id, cancel_message) => {
            if (!complete_tracked_operation_with_close (
                    ActiveOperation.TRIMMING, operation_id, true)) {
                return;
            }

            status_area.set_status (
                cancel_message,
                StatusIcon.CANCELLED_ICON,
                StatusIcon.CANCELLED_CSS
            );
        });

        // ── Combine Videos action ────────────────────────────────────────────
        if (app.lookup_action ("combine-videos") == null) {
            var combine_action = new GLib.SimpleAction ("combine-videos", null);
            combine_action.activate.connect (on_combine_videos_action);
            app.add_action (combine_action);
        }

        // ── Generate Collage action ──────────────────────────────────────────
        if (app.lookup_action ("generate-collage") == null) {
            var collage_action = new GLib.SimpleAction ("generate-collage", null);
            collage_action.activate.connect (on_generate_collage_action);
            app.add_action (collage_action);
        }

        subtitles_tab.subtitle_extract_requested.connect ((input_file, stream, output_path) => {
            uint64 operation_id;
            if (!reserve_pending_operation (ActiveOperation.SUBTITLE_EXTRACT, out operation_id)) {
                status_area.set_status (
                    @"A $(get_operation_label (current_operation)) $(get_operation_activity_phrase ()). Cancel it before starting another one.",
                    StatusIcon.WARNING_ICON, StatusIcon.WARNING_CSS
                );
                return;
            }

            start_subtitle_extract (operation_id, input_file, stream, output_path);
        });
        subtitles_tab.subtitle_extract_all_requested.connect ((input_file, output_dir, base_name) => {
            uint64 operation_id;
            if (!reserve_pending_operation (ActiveOperation.SUBTITLE_EXTRACT, out operation_id)) {
                status_area.set_status (
                    @"A $(get_operation_label (current_operation)) $(get_operation_activity_phrase ()). Cancel it before starting another one.",
                    StatusIcon.WARNING_ICON, StatusIcon.WARNING_CSS
                );
                return;
            }

            start_subtitle_extract_all (operation_id, input_file, output_dir, base_name);
        });
        subtitles_tab.subtitle_extract_succeeded.connect ((operation_id, output_result) => {
            if (!complete_tracked_operation (
                    ActiveOperation.SUBTITLE_EXTRACT, operation_id, true)) {
                return;
            }

            post_success_toast ("Subtitles extracted", output_result);
            maybe_finish_close_after_cancellation ();
        });
        subtitles_tab.subtitle_extract_failed.connect ((operation_id) => {
            complete_tracked_operation_with_close (
                ActiveOperation.SUBTITLE_EXTRACT, operation_id, true);
        });
        subtitles_tab.subtitle_extract_cancelled.connect ((operation_id) => {
            complete_tracked_operation_with_close (
                ActiveOperation.SUBTITLE_EXTRACT, operation_id, true);
        });
        subtitles_tab.subtitle_apply_succeeded.connect ((operation_id, output_result) => {
            if (!complete_tracked_operation (
                    ActiveOperation.SUBTITLE_APPLY, operation_id, true)) {
                return;
            }

            post_success_toast ("Subtitles applied", output_result);
            maybe_finish_close_after_cancellation ();
        });
        subtitles_tab.subtitle_apply_failed.connect ((operation_id) => {
            complete_tracked_operation_with_close (
                ActiveOperation.SUBTITLE_APPLY, operation_id, true);
        });
        subtitles_tab.subtitle_apply_cancelled.connect ((operation_id) => {
            complete_tracked_operation_with_close (
                ActiveOperation.SUBTITLE_APPLY, operation_id, true);
        });

        // ── Audio extraction signals ─────────────────────────────────────
        audio_tab.audio_extract_all_requested.connect (() => {
            if (!can_start_primary_operation ()) {
                status_area.set_status (
                    @"A $(get_operation_label (current_operation)) $(get_operation_activity_phrase ()). Cancel it before starting another one.",
                    StatusIcon.WARNING_ICON, StatusIcon.WARNING_CSS);
                return;
            }

            uint64 operation_id;
            if (!reserve_pending_operation (ActiveOperation.AUDIO_EXTRACT, out operation_id))
                return;
            start_audio_extract_all (operation_id);
        });

        audio_tab.audio_extract_succeeded.connect ((operation_id, output_result) => {
            // Matches Extract, Remove, and Add operations
            ActiveOperation op = resolve_audio_operation ();

            if (!complete_tracked_operation (op, operation_id, true)) {
                return;
            }

            string toast_title;
            if (output_result.summary.length > 0) {
                toast_title = output_result.summary;
            } else {
                switch (op) {
                case ActiveOperation.AUDIO_REMOVE:
                    toast_title = "Audio removed"; break;
                case ActiveOperation.AUDIO_ADD:
                    toast_title = "Audio added"; break;
                case ActiveOperation.AUDIO_REORDER:
                    toast_title = "Audio streams reordered"; break;
                default:
                    toast_title = "Audio extraction complete"; break;
                }
            }
            post_success_toast (toast_title, output_result);

            controller.apply_operation_output (output_result);

            maybe_finish_close_after_cancellation ();
        });
        audio_tab.audio_extract_failed.connect ((operation_id) => {
            complete_tracked_operation_with_close (
                resolve_audio_operation (), operation_id, true);
        });
        audio_tab.audio_extract_cancelled.connect ((operation_id) => {
            complete_tracked_operation_with_close (
                resolve_audio_operation (), operation_id, true);
        });

        // ── Close-request guard: prevent orphaned FFmpeg processes ────────
        close_request.connect (on_close_request);
        ((Gtk.Widget) this).destroy.connect (() => {
            bulk_playback.shutdown ();
            if (bulk_preview_cancel != null) bulk_preview_cancel.cancel ();
        });
    }

    private static bool is_single_file_page (string? page) {
        return page == "trim" || page == "audio" || page == "subtitles";
    }

    private BaseCodecTab? bulk_codec_tab (string codec) {
        switch (codec) {
        case "svt-av1": return svt_tab;
        case "x265": return x265_tab;
        case "x264": return x264_tab;
        case "vp9": return vp9_tab;
        default: return null;
        }
    }

    private string bulk_output_folder () {
        string output = file_pickers.output_entry.get_text ().strip ();
        return output.length > 0 ? output
            : Path.build_filename (file_pickers.source_path, "Converted");
    }

    private void on_input_source_changed () {
        bool folder = file_pickers.kind == InputSourceKind.FOLDER;
        bulk_controller.reset_queue ();
        bulk_box.set_visible (folder);
        foreach (string page in new string[] { "trim", "audio", "subtitles" }) {
            Widget? child = view_stack.get_child_by_name (page);
            if (child != null)
                child.set_sensitive (!folder);
        }
        if (folder && is_single_file_page (view_stack.visible_child_name))
            view_stack.set_visible_child_name ("general");
        if (bulk_preview_cancel != null)
            bulk_preview_cancel.cancel ();
        bulk_preview_generation++;
        if (folder)
            preview_bulk_folder.begin ();
        update_convert_sensitivity ();
    }

    private async void preview_bulk_folder () {
        bulk_playback.clear ();
        hamburger.set_bulk_playback_available (false, false);
        if (bulk_preview_cancel != null)
            bulk_preview_cancel.cancel ();
        var cancellable = new Cancellable ();
        bulk_preview_cancel = cancellable;
        uint generation = ++bulk_preview_generation;
        string folder = file_pickers.source_path;
        bulk_destination.set_label ("Output: " + bulk_output_folder ());
        bulk_destination.set_tooltip_text (bulk_output_folder ());
        bulk_summary.set_label ("Scanning folder…");
        try {
            var items = yield BulkConversionController.scan_folder (folder, bulk_output_folder (), cancellable);
            if (!cancellable.is_cancelled () && generation == bulk_preview_generation
                    && file_pickers.kind == InputSourceKind.FOLDER && is_effectively_idle ()) {
                bulk_preview_cancel = null;
                render_bulk_items (items);
            }
        } catch (Error e) {
            if (!cancellable.is_cancelled () && generation == bulk_preview_generation)
                bulk_summary.set_label ("Could not scan folder: " + e.message);
        }
        if (bulk_preview_cancel == cancellable)
            bulk_preview_cancel = null;
    }

    private void render_bulk_items (GenericArray<BulkItem> items) {
        bulk_playback.replace (items);
        update_bulk_summary ();
    }

    private void update_bulk_summary () {
        if (bulk_preview_cancel != null) return;
        uint total = bulk_playback.entries.get_n_items ();
        bulk_summary.set_label (total == 0 ? "No supported videos in this folder. Subfolders are excluded."
            : "%u videos · %u completed · %u ready · %u failed. Processed one at a time.".printf (
                total, bulk_playback.completed, bulk_playback.ready, bulk_playback.failed)
                + (bulk_playback.outputs == 0 ? " Output playback becomes available after completion." : ""));
        hamburger.set_bulk_playback_available (bulk_playback.inputs > 0, bulk_playback.outputs > 0);
    }

    private void close_bulk_playback () {
        if (bulk_playback_dialog != null) {
            bulk_playback_dialog.stop ();
            bulk_playback_dialog.force_close ();
            bulk_playback_dialog = null;
        }
    }

    private void show_bulk_playback (bool output) {
        if (file_pickers.kind != InputSourceKind.FOLDER) return;
        bulk_playback.recheck_unavailable.begin ();
        if (bulk_playback_dialog != null && bulk_playback_dialog.is_output () != output)
            close_bulk_playback ();
        if (bulk_playback_dialog == null) {
            var dialog = new BulkPlaybackDialog (bulk_playback, output);
            bulk_playback_dialog = dialog;
            dialog.dismissed.connect ((closed) => {
                if (bulk_playback_dialog == closed) bulk_playback_dialog = null;
            });
        }
        bulk_playback_dialog.present (this);
    }

#if BULK_PLAYBACK_TEST_BUILD
    internal FilePickers playback_pickers_for_test () { return file_pickers; }
    internal BulkConversionController playback_controller_for_test () { return bulk_controller; }
    internal void playback_convert_for_test () { start_bulk ("x264", true, false); }
    internal BulkPlaybackModel playback_model_for_test () { return bulk_playback; }
    internal BulkPlaybackDialog? playback_dialog_for_test () { return bulk_playback_dialog; }
    internal void playback_items_for_test (GenericArray<BulkItem> items) { render_bulk_items (items); }
    internal bool playback_bulk_visible_for_test () { return bulk_box.visible; }
    internal bool playback_trim_sensitive_for_test () { return view_stack.get_child_by_name ("trim").sensitive; }
    internal BaseCodecTab? select_codec_for_test (string codec) {
        view_stack.set_visible_child_name (codec);
        return bulk_codec_tab (codec);
    }
    internal void convert_for_test () { on_convert_clicked (); }
    internal string console_text_for_test () { return console_tab.console_view.buffer.text; }
#endif

    private void set_bulk_controls_locked (bool locked) {
        file_pickers.set_operation_locked (locked);
        bulk_rescan.set_sensitive (!locked);
        general_tab.set_sensitive (!locked);
        svt_tab.set_sensitive (!locked);
        x265_tab.set_sensitive (!locked);
        x264_tab.set_sensitive (!locked);
        vp9_tab.set_sensitive (!locked);
    }

    private BulkConversionSettings capture_bulk_settings (BaseCodecTab tab, string codec) {
        var settings = new BulkConversionSettings ();
        settings.codec = codec;
        settings.two_pass = tab.get_two_pass ();
        settings.general_settings = general_tab.snapshot_settings (tab.snapshot_pixel_format_settings ());
        settings.codec_settings = tab.snapshot_settings (settings.general_settings);
        settings.general_settings.pixel_format = settings.codec_settings.pixel_format.copy ();
        settings.general_settings.video_filters.select_bit_depth (settings.codec_settings.pixel_format.ten_bit_selected);
        settings.builder_settings = tab.get_codec_builder ().snapshot_settings (settings.general_settings);
        settings.codec_settings.audio_settings.enabled = tab.audio_settings.get_audio_enabled_requested ();
        settings.codec_settings.audio_settings.preserve_all_audio_tracks = tab.audio_settings.get_keep_all_audio_requested ();
        settings.timing = general_tab.snapshot_timing_only ();
        settings.runtime_options = ConversionRuntimeOptions.capture_current ();
        settings.naming = OutputNamingSettingsSnapshot.capture_current ();
        settings.target_mb = tab.get_target_mb ();
        settings.match_source_size = tab.match_source_size_active;
        settings.quality_mode = tab.get_quality_mode_active ();
        settings.quality_intent = tab.get_quality_intent ();
        settings.content_override = tab.get_content_override ();
        settings.optimize_for_delivery = tab.get_optimize_for_delivery ();
        settings.strip_audio = tab.get_strip_audio_active ()
            || !settings.codec_settings.audio_settings.enabled;
        return settings;
    }

    private bool bulk_edit_pending = false;

    private void watch_bulk_edits (Widget widget) {
        widget.notify.connect ((property) => {
            string name = property.name;
            if (name != "selected" && name != "value" && name != "active"
                    && name != "enable-expansion" && name != "text") return;
            if (bulk_edit_pending || file_pickers.kind != InputSourceKind.FOLDER
                    || !is_effectively_idle ()) return;
            bulk_edit_pending = true;
            Idle.add (() => {
                bulk_edit_pending = false;
                if (file_pickers.kind == InputSourceKind.FOLDER && is_effectively_idle ()) {
                    string codec = view_stack.visible_child_name ?? "";
                    BaseCodecTab? tab = bulk_codec_tab (codec);
                    if (tab != null)
                        bulk_controller.observe_settings (capture_bulk_settings (tab, codec));
                }
                return Source.REMOVE;
            });
        });
        for (Widget? child = widget.get_first_child (); child != null; child = child.get_next_sibling ())
            watch_bulk_edits (child);
    }

    private void start_bulk (string codec, bool convert, bool optimize = false) {
        BaseCodecTab? tab = bulk_codec_tab (codec);
        if (file_pickers.kind != InputSourceKind.FOLDER || tab == null
                || !can_start_primary_operation () || combine_window != null || collage_window != null) {
            status_area.set_status ("Choose a codec tab and finish the current operation before processing a folder.",
                StatusIcon.WARNING_ICON, StatusIcon.WARNING_CSS);
            return;
        }
        var settings = capture_bulk_settings (tab, codec);
        uint64 operation_id;
        if (!reserve_pending_operation (ActiveOperation.BULK_CONVERTING, out operation_id))
            return;
        if (bulk_preview_cancel != null)
            bulk_preview_cancel.cancel ();
        bulk_preview_generation++;
        activate_cancel (ActiveOperation.BULK_CONVERTING, operation_id);
        set_bulk_controls_locked (true);
        bulk_destination.set_label ("%s · Output: %s · Files are processed one at a time.".printf (
            codec.up (), bulk_output_folder ()));
        bulk_controller.run.begin (file_pickers.source_path, bulk_output_folder (), settings, convert, operation_id, optimize);
    }

    private bool complete_tracked_operation_with_close (ActiveOperation operation,
                                                        uint64 operation_id,
                                                        bool drain_auto_convert_queue) {
        bool completed = complete_tracked_operation (
            operation, operation_id, drain_auto_convert_queue);
        if (completed) {
            maybe_finish_close_after_cancellation ();
        }
        return completed;
    }

    // ═════════════════════════════════════════════════════════════════════════
    //  COMPONENT CREATION
    //
    //  Components receive StatusArea (not raw Label + ProgressBar) so this
    //  class doesn't reach into StatusArea's internal widget structure.
    // ═════════════════════════════════════════════════════════════════════════

    // Page holder (ScrolledWindow or Adw.Bin) → the tab it will show.
    private HashTable<Widget, Widget> deferred_page_content =
        new HashTable<Widget, Widget> (direct_hash, direct_equal);

    private void create_components () {
        file_pickers = new FilePickers ();
        general_tab  = new GeneralTab ();
        svt_tab      = new SvtAv1Tab ();
        x265_tab     = new X265Tab ();
        x264_tab     = new X264Tab ();
        vp9_tab      = new Vp9Tab ();
        info_tab     = new InformationTab ();
        console_tab  = new ConsoleTab ();
        status_area  = new StatusArea ();

        trim_tab = new TrimTab ();
        trim_tab.general_tab = general_tab;
        trim_tab.svt_tab     = svt_tab;
        trim_tab.x265_tab   = x265_tab;
        trim_tab.x264_tab   = x264_tab;
        trim_tab.vp9_tab    = vp9_tab;

        audio_tab = new AudioTab ();

        subtitles_tab = new SubtitlesTab ();
        subtitles_tab.file_pickers = file_pickers;
        subtitles_tab.general_tab  = general_tab;
        subtitles_tab.svt_tab      = svt_tab;
        subtitles_tab.x265_tab     = x265_tab;
        subtitles_tab.x264_tab     = x264_tab;
        subtitles_tab.vp9_tab      = vp9_tab;
        subtitles_tab.set_ui_refs (status_area, console_tab);

        hamburger = new HamburgerMenu (this, file_pickers);

        converter = new Converter (status_area, console_tab, general_tab);
    }

    // ═════════════════════════════════════════════════════════════════════════
    //  LAYOUT — Adw.ViewStack + ViewSwitcher + Breakpoints
    // ═════════════════════════════════════════════════════════════════════════

    private void build_layout () {
        var toolbar_view = new Adw.ToolbarView ();

        var header = new Adw.HeaderBar ();
        header.pack_start (hamburger.get_button ());

        view_stack = new Adw.ViewStack ();
        view_stack.set_vexpand (true);
        // Size the stack from the visible page only, so hidden pages are not
        // measured at startup.
        view_stack.set_hhomogeneous (false);
        view_stack.set_vhomogeneous (false);

        add_scrolled_page (view_stack, general_tab, "general",  "General",      "preferences-system-symbolic");
        add_scrolled_page (view_stack, svt_tab,     "svt-av1",  "SVT-AV1",     "video-x-generic-symbolic");
        add_scrolled_page (view_stack, x265_tab,    "x265",     "x265",        "video-x-generic-symbolic");
        add_scrolled_page (view_stack, x264_tab,    "x264",     "x264",        "video-x-generic-symbolic");
        add_scrolled_page (view_stack, vp9_tab,     "vp9",      "VP9",         "video-x-generic-symbolic");
        add_scrolled_page (view_stack, trim_tab,    "trim",     "Crop & Trim", "edit-cut-symbolic");
        add_scrolled_page (view_stack, audio_tab,   "audio",    "Audio",       "audio-x-generic-symbolic");
        add_scrolled_page (view_stack, subtitles_tab, "subtitles", "Subtitles", "media-view-subtitles-symbolic");

        var info_holder = new Adw.Bin ();
        deferred_page_content.insert (info_holder, info_tab);
        var info_page = view_stack.add_titled (info_holder, "info", "Information");
        info_page.set_icon_name ("dialog-information-symbolic");

        add_scrolled_page (view_stack, console_tab, "console",  "Console",     "utilities-terminal-symbolic");

        // Attach the page that is showing now, and each other page when it
        // is first selected (by the user or by set_visible_child_name).
        attach_deferred_page_content (view_stack.get_visible_child ());
        view_stack.notify["visible-child"].connect (() => {
            attach_deferred_page_content (view_stack.get_visible_child ());
        });

        var view_switcher = new Adw.ViewSwitcher ();
        view_switcher.set_stack (view_stack);
        view_switcher.set_policy (Adw.ViewSwitcherPolicy.WIDE);
        header.set_title_widget (view_switcher);

        var window_title = new Adw.WindowTitle ("FFmpeg Converter GTK", "");

        toolbar_view.add_top_bar (header);

        // ── Content area ─────────────────────────────────────────────────────
        var content_box = new Box (Orientation.VERTICAL, 24);
        content_box.set_margin_top (32);
        content_box.set_margin_bottom (32);
        content_box.set_margin_start (32);
        content_box.set_margin_end (32);

        content_box.append (file_pickers);
        bulk_box = new Box (Orientation.VERTICAL, 6);
        bulk_box.set_visible (false);
        bulk_summary = new Label ("Folder conversion");
        bulk_summary.set_xalign (0);
        bulk_summary.set_wrap (true);
        var bulk_header = new Box (Orientation.HORIZONTAL, 12);
        bulk_summary.set_hexpand (true);
        bulk_header.append (bulk_summary);
        bulk_rescan = new Button.with_label ("Rescan");
        bulk_rescan.set_tooltip_text ("Start a new queue from the folder, including previously completed files");
        bulk_rescan.clicked.connect (() => {
            if (!is_effectively_idle ()) return;
            bulk_controller.reset_queue ();
            preview_bulk_folder.begin ();
        });
        bulk_header.append (bulk_rescan);
        bulk_box.append (bulk_header);
        bulk_destination = new Label ("");
        bulk_destination.set_xalign (0);
        bulk_destination.set_ellipsize (Pango.EllipsizeMode.MIDDLE);
        bulk_box.append (bulk_destination);
        var feedback = new BulkPlaybackFeedback (this);
        bulk_list = new ListView (new NoSelection (bulk_playback.entries),
            BulkPlaybackRow.factory (true, false, bulk_playback, feedback.report));
        bulk_list.add_css_class ("boxed-list");
        var bulk_scroll = new ScrolledWindow ();
        bulk_scroll.set_policy (PolicyType.NEVER, PolicyType.AUTOMATIC);
        bulk_scroll.set_min_content_height (48);
        bulk_scroll.set_max_content_height (150);
        bulk_scroll.set_propagate_natural_height (true);
        bulk_scroll.set_child (bulk_list);
        bulk_box.append (bulk_scroll);
        content_box.append (bulk_box);
        content_box.append (view_stack);
        content_box.append (build_button_bar ());
        content_box.append (status_area);

        // ── Toast overlay: wraps content for non-intrusive notifications ──
        toast_overlay = new Adw.ToastOverlay ();
        toast_overlay.set_child (content_box);

        toolbar_view.set_content (toast_overlay);

        // ── Bottom bar: revealed when window is too narrow for header tabs ──
        var switcher_bar = new Adw.ViewSwitcherBar ();
        switcher_bar.set_stack (view_stack);
        switcher_bar.set_reveal (false);
        toolbar_view.add_bottom_bar (switcher_bar);

        // ── Responsive breakpoints ──────────────────────────────────────────
        // Medium: switch header tabs to icon-only when space is limited
        var bp_medium = new Adw.Breakpoint (
            Adw.BreakpointCondition.parse ("max-width: 1610sp")
        );
        var narrow_policy = Value (typeof (Adw.ViewSwitcherPolicy));
        narrow_policy.set_enum ((int) Adw.ViewSwitcherPolicy.NARROW);
        bp_medium.add_setter (view_switcher, "policy", narrow_policy);
        add_breakpoint (bp_medium);

        // Narrow: move tabs to bottom bar, show title in header
        var bp_narrow = new Adw.Breakpoint (
            Adw.BreakpointCondition.parse ("max-width: 900sp")
        );
        var reveal_true = Value (typeof (bool));
        reveal_true.set_boolean (true);
        bp_narrow.add_setter (switcher_bar, "reveal", reveal_true);
        var title_val = Value (typeof (Gtk.Widget));
        title_val.set_object (window_title);
        bp_narrow.add_setter (header, "title-widget", title_val);
        add_breakpoint (bp_narrow);

        set_content (toolbar_view);

        // Disable the Convert button on tabs where it has no function
        view_stack.notify["visible-child-name"].connect (() => {
            if (file_pickers.kind == InputSourceKind.FOLDER
                    && is_single_file_page (view_stack.visible_child_name)) {
                view_stack.set_visible_child_name ("general");
                return;
            }
            update_convert_sensitivity ();
            clear_keep_all_audio_on_trim_tab ();
        });
        update_convert_sensitivity ();
    }

    /**
     * Enable the Convert button only on tabs that support conversion.
     *
     * Uses a whitelist so that new tabs default to disabled rather than
     * accidentally enabled.
     */
    private void update_convert_sensitivity () {
        string? page = view_stack.visible_child_name;
        bool active = page == "svt-av1" || page == "x265" || page == "x264"
                   || page == "vp9"     || page == "trim" || page == "audio"
                   || page == "subtitles";
        bool folder = file_pickers.kind == InputSourceKind.FOLDER;
        if (folder && is_single_file_page (page))
            active = false;
        bool resolved = folder || file_pickers.kind == InputSourceKind.FILE;
        convert_button.set_label (folder ? "Convert Folder" : "Convert");
        convert_button.set_sensitive (active && resolved && can_start_primary_operation ());
    }

    /**
     * Turn off "Keep All Audio Tracks" when the user navigates to the
     * Crop & Trim tab.  Crop & Trim always outputs a single audio track,
     * so leaving the toggle on would silently ignore the user's choice.
     */
    private void clear_keep_all_audio_on_trim_tab () {
        if (file_pickers.kind == InputSourceKind.FOLDER
                || view_stack.visible_child_name != "trim") return;
        if (svt_tab != null)  svt_tab.audio_settings.clear_keep_all_audio ();
        if (x265_tab != null) x265_tab.audio_settings.clear_keep_all_audio ();
        if (x264_tab != null) x264_tab.audio_settings.clear_keep_all_audio ();
        if (vp9_tab != null)  vp9_tab.audio_settings.clear_keep_all_audio ();
    }

    private bool is_effectively_idle () {
        return current_operation == ActiveOperation.IDLE && !smart_optimizer_active;
    }

    private bool can_start_primary_operation () {
        return is_effectively_idle () && !general_tab.is_source_detection_active ();
    }

    private string get_operation_label (ActiveOperation operation,
                                        string idle_fallback = "operation") {
        switch (operation) {
        case ActiveOperation.CONVERTING:     return "conversion";
        case ActiveOperation.BULK_CONVERTING: return "folder conversion";
        case ActiveOperation.TRIMMING:       return "export";
        case ActiveOperation.COMBINING:      return "combine";
        case ActiveOperation.SUBTITLE_EXTRACT: return "subtitle extraction";
        case ActiveOperation.SUBTITLE_APPLY: return "subtitle apply";
        case ActiveOperation.AUDIO_EXTRACT:  return "audio extraction";
        case ActiveOperation.AUDIO_REMOVE:   return "audio removal";
        case ActiveOperation.AUDIO_ADD:      return "audio muxing";
        case ActiveOperation.AUDIO_REORDER:  return "audio reorder";
        default:                             return idle_fallback;
        }
    }

    private string get_operation_activity_phrase () {
        return operation_launch_pending ? "is already being prepared" : "is already running";
    }

    public bool is_operation_idle () {
        return is_effectively_idle ();
    }

    /** Resolve the current audio operation type for signal dispatch. */
    private ActiveOperation resolve_audio_operation () {
        switch (current_operation) {
        case ActiveOperation.AUDIO_REMOVE:  return ActiveOperation.AUDIO_REMOVE;
        case ActiveOperation.AUDIO_ADD:     return ActiveOperation.AUDIO_ADD;
        case ActiveOperation.AUDIO_REORDER: return ActiveOperation.AUDIO_REORDER;
        default:                            return ActiveOperation.AUDIO_EXTRACT;
        }
    }

    /** Wrap a widget in a ScrolledWindow and add as a ViewStack page with icon. */
    private void add_scrolled_page (Adw.ViewStack stack, Widget child,
                                    string name, string title, string icon) {
        var scrolled = new ScrolledWindow ();
        scrolled.set_vexpand (true);
        scrolled.set_policy (PolicyType.NEVER, PolicyType.AUTOMATIC);
        deferred_page_content.insert (scrolled, child);
        var page = stack.add_titled (scrolled, name, title);
        page.set_icon_name (icon);
    }

    /**
     * Put a page's tab into the window the first time the page is shown.
     *
     * Every tab is built at startup, because the tabs, the controller and the
     * folder workflow read each other's widgets. A tab that is not yet in the
     * window costs only its construction: GTK does not style, measure or
     * realize it. Attaching all ten up front cost about 30 MB of heap and
     * most of the start-up layout work for pages the user may never open.
     */
    private void attach_deferred_page_content (Widget? holder) {
        if (holder == null) return;
        Widget? content = deferred_page_content.lookup (holder);
        if (content == null) return;
        deferred_page_content.remove (holder);
        if (holder is ScrolledWindow)
            ((ScrolledWindow) holder).set_child (content);
        else if (holder is Adw.Bin)
            ((Adw.Bin) holder).set_child (content);
    }

    /** Build the Cancel + Convert button row. */
    private Box build_button_bar () {
        var bar = new Box (Orientation.HORIZONTAL, 24);
        bar.set_hexpand (true);
        bar.set_margin_bottom (16);

        cancel_button = new Button.with_label ("Cancel");
        cancel_button.add_css_class ("destructive-action");
        cancel_button.set_size_request (200, 48);
        cancel_button.set_sensitive (false);
        cancel_button.clicked.connect (on_cancel_clicked);
        bar.append (cancel_button);

        var spacer = new Box (Orientation.HORIZONTAL, 0);
        spacer.set_hexpand (true);
        bar.append (spacer);

        convert_button = new Button.with_label ("Convert");
        convert_button.add_css_class ("suggested-action");
        convert_button.set_size_request (200, 48);
        convert_button.clicked.connect (on_convert_clicked);
        bar.append (convert_button);

        return bar;
    }

    // ═════════════════════════════════════════════════════════════════════════
    //  USER ACTIONS — Convert
    //
    //  The old on_convert_clicked handled four code paths in a single 75-line
    //  method.  Now it's a short dispatcher that delegates to per-path
    //  methods, each with its own validation and overwrite logic.
    // ═════════════════════════════════════════════════════════════════════════

    private void on_convert_clicked () {
        if (!can_start_primary_operation ()) {
            status_area.set_status (
                @"A $(get_operation_label (current_operation)) $(get_operation_activity_phrase ()). " +
                "Cancel it before starting another one.",
                StatusIcon.WARNING_ICON, StatusIcon.WARNING_CSS
            );
            return;
        }

        string? page = view_stack.visible_child_name;

        if (file_pickers.kind == InputSourceKind.FOLDER) {
            start_bulk (page ?? "", true);
            return;
        }
        if (file_pickers.kind != InputSourceKind.FILE)
            return;

        // ── Audio has extraction, removal, and add paths ──────────────────
        if (page == "audio") {
            if (audio_tab.get_mode () == AudioTabMode.REMOVE) {
                if (!audio_tab.can_remove ()) {
                    status_area.set_status (
                        "Load a file with audio to remove audio tracks!",
                        StatusIcon.WARNING_ICON, StatusIcon.WARNING_CSS);
                    return;
                }

                uint64 operation_id;
                if (!reserve_pending_operation (ActiveOperation.AUDIO_REMOVE, out operation_id))
                    return;
                start_audio_remove (operation_id);
                return;
            }

            if (audio_tab.get_mode () == AudioTabMode.ADD) {
                if (!audio_tab.can_add_audio ()) {
                    status_area.set_status (
                        "Select a video file and an audio file to add!",
                        StatusIcon.WARNING_ICON, StatusIcon.WARNING_CSS);
                    return;
                }

                uint64 operation_id;
                if (!reserve_pending_operation (ActiveOperation.AUDIO_ADD, out operation_id))
                    return;
                start_audio_add (operation_id);
                return;
            }

            if (audio_tab.get_mode () == AudioTabMode.REORDER) {
                string? reorder_problem = audio_tab.get_reorder_problem ();
                if (reorder_problem != null) {
                    status_area.set_status (reorder_problem,
                        StatusIcon.WARNING_ICON, StatusIcon.WARNING_CSS);
                    return;
                }

                uint64 operation_id;
                if (!reserve_pending_operation (ActiveOperation.AUDIO_REORDER, out operation_id))
                    return;
                start_audio_reorder (operation_id);
                return;
            }

            if (!audio_tab.can_extract ()) {
                status_area.set_status (
                    "Load a file with audio to begin extraction!",
                    StatusIcon.WARNING_ICON, StatusIcon.WARNING_CSS);
                return;
            }

            uint64 operation_id;
            if (!reserve_pending_operation (ActiveOperation.AUDIO_EXTRACT, out operation_id))
                return;
            start_audio_extract (operation_id);
            return;
        }

        // ── Subtitles has its own path (remux / burn-in, no codec tab) ────
        if (page == "subtitles") {
            if (!subtitles_tab.can_apply ()) {
                status_area.set_status (
                    "Load a file with subtitle tracks or add external subtitles first!",
                    StatusIcon.WARNING_ICON, StatusIcon.WARNING_CSS);
                return;
            }

            uint64 operation_id;
            if (!reserve_pending_operation (ActiveOperation.SUBTITLE_APPLY, out operation_id))
                return;
            start_subtitle_apply (operation_id);
            return;
        }

        // ── Look up the codec tab for all other convertible pages ─────────
        ICodecTab? codec_tab = lookup_codec_tab (page);
        if (codec_tab == null) {
            status_area.set_status (
                "Please select a codec tab (SVT-AV1, x265, x264, VP9, Crop & Trim, or Subtitles) first!",
                StatusIcon.WARNING_ICON, StatusIcon.WARNING_CSS);
            return;
        }

        // ── Validate input file early (covers both trim and codec paths) ──
        string input_file = file_pickers.input_entry.get_text ();
        if (input_file == "") {
            status_area.set_status ("Please select an input file first!",
                StatusIcon.WARNING_ICON, StatusIcon.WARNING_CSS);
            return;
        }

        if (codec_audio_probe_pending (codec_tab, input_file)) {
            status_area.set_status (
                "Checking source audio stream. Please wait a moment and try again.",
                StatusIcon.WAITING_ICON, StatusIcon.WAITING_CSS);
            return;
        }

        // ── Dispatch to the appropriate conversion path ───────────────────
        if (codec_tab is TrimTab) {
            uint64 operation_id;
            if (!reserve_pending_operation (ActiveOperation.TRIMMING, out operation_id))
                return;
            start_trim_operation ((TrimTab) codec_tab, input_file, operation_id);
        } else {
            uint64 operation_id;
            if (!reserve_pending_operation (ActiveOperation.CONVERTING, out operation_id))
                return;
            start_codec_conversion (input_file, codec_tab, operation_id);
        }
    }

    /**
     * Map a ViewStack page name to its ICodecTab.
     * Returns null for non-convertible pages.
     */
    private ICodecTab? lookup_codec_tab (string? page) {
        switch (page) {
            case "svt-av1": return svt_tab;
            case "x265":    return x265_tab;
            case "x264":    return x264_tab;
            case "vp9":     return vp9_tab;
            case "trim":    return trim_tab;
            default:         return null;
        }
    }

    private bool codec_audio_probe_pending (ICodecTab codec_tab, string input_file) {
        BaseCodecTab? base_codec_tab = codec_tab as BaseCodecTab;
        if (base_codec_tab == null) {
            return false;
        }

        return base_codec_tab.audio_settings.is_audio_probe_pending ()
            && base_codec_tab.audio_settings.get_audio_enabled_requested ()
            && !base_codec_tab.strips_optimized_audio (input_file);
    }

    private delegate void ProceedCallback ();
    private delegate void DialogResponseCallback (string response);
    private delegate BaseCodecTab? PixelFormatTabProvider ();

    private bool has_explicit_pixel_format_selection (BaseCodecTab? codec_tab) {
        if (codec_tab == null) {
            return false;
        }

        PixelFormatSettingsSnapshot snapshot =
            codec_tab.snapshot_pixel_format_settings ();
        return snapshot.eight_bit_selected || snapshot.ten_bit_selected;
    }

    private async int get_cached_input_bit_depth_async (string input_file,
                                                        Cancellable? cancellable = null) {
        if (input_file == "")
            return 0;

        ConversionUtils.FileSignature? current_signature =
            ConversionUtils.query_file_signature (input_file);

        if (current_signature != null) {
            var cached_entry = cached_input_bit_depth.lookup (current_signature);
            if (cached_entry != null && cached_entry.value > 0)
                return cached_entry.value;
        }

        int probed_bits = yield FfprobeUtils.probe_video_bit_depth_async (
            input_file, cancellable);
        if (probed_bits > 0 && current_signature != null) {
            cached_input_bit_depth.store (current_signature, probed_bits);
        }

        return probed_bits;
    }

    private void maybe_warn_implicit_depth_downgrade (string input_file,
                                                      owned PixelFormatTabProvider get_codec_tab,
                                                      owned ProceedCallback on_continue,
                                                      owned ProceedCallback? on_cancel = null) {
        BaseCodecTab? codec_tab = get_codec_tab ();
        if (codec_tab == null || has_explicit_pixel_format_selection (codec_tab)) {
            on_continue ();
            return;
        }

        var cancellable = begin_preflight_probe ();
        get_cached_input_bit_depth_async.begin (input_file, cancellable, (obj, res) => {
            int source_bits = get_cached_input_bit_depth_async.end (res);
            finish_preflight_probe (cancellable);

            if (cancellable.is_cancelled ())
                return;

            BaseCodecTab? current_codec_tab = get_codec_tab ();
            if (current_codec_tab == null
                || has_explicit_pixel_format_selection (current_codec_tab)) {
                on_continue ();
                return;
            }

            if (source_bits <= 8) {
                on_continue ();
                return;
            }

            string source_depth = "%d-bit".printf (source_bits);
            string fallback_depth = "8-bit";
            string warning_summary =
                @"The source video appears to be $source_depth, but no output bit depth is selected in the active codec tab.";
            string warning_detail =
                @"Depending on the encoder, FFmpeg may fall back to $fallback_depth unless you explicitly enable 10-Bit Color.";

            console_tab.add_line (
                "[Bit-depth warning] " + warning_summary + " " + warning_detail);

            if (!AppSettings.get_default ().show_bit_depth_warning_dialog) {
                on_continue ();
                return;
            }

            var dialog = new Adw.AlertDialog (
                "Output Bit Depth Is Unset",
                warning_summary + "\n\n" + warning_detail
            );

            dialog.add_response ("cancel", "Cancel");
            dialog.add_response ("continue", "Continue");
            dialog.set_response_appearance ("continue", Adw.ResponseAppearance.SUGGESTED);
            dialog.set_default_response ("continue");
            dialog.set_close_response ("cancel");

            choose_preflight_dialog (dialog, (response) => {
                if (response == "continue") {
                    on_continue ();
                } else if (on_cancel != null) {
                    on_cancel ();
                }
            });
        });
    }

    private bool get_svt_av1_chroma_warning (BaseCodecTab svt_codec_tab,
                                             out string requested_format,
                                             out string effective_format) {
        requested_format = "";
        effective_format = "";

        PixelFormatSettingsSnapshot pixel_format =
            svt_codec_tab.snapshot_pixel_format_settings ();

        if (pixel_format.ten_bit_selected) {
            requested_format = pixel_format.ten_bit_format_text;
            effective_format = "10-bit 4:2:0";
        } else if (pixel_format.eight_bit_selected) {
            requested_format = pixel_format.eight_bit_format_text;
            effective_format = "8-bit 4:2:0";
        } else {
            return false;
        }

        return !requested_format.contains (Chroma.C420);
    }

    private void maybe_warn_svt_av1_chroma_downgrade (BaseCodecTab svt_codec_tab,
                                                      owned ProceedCallback on_continue,
                                                      owned ProceedCallback? on_cancel = null) {
        string requested_format;
        string effective_format;
        if (!get_svt_av1_chroma_warning (
                svt_codec_tab, out requested_format, out effective_format)) {
            on_continue ();
            return;
        }

        var dialog = new Adw.AlertDialog (
            "SVT-AV1 Will Encode as 4:2:0",
            @"The active codec tab is set to $requested_format, but SVT-AV1 in this app/runtime encodes as $effective_format.\n\nIf you continue, the output will use $effective_format."
        );

        dialog.add_response ("cancel", "Cancel");
        dialog.add_response ("continue", @"Convert as $effective_format");
        dialog.set_response_appearance ("continue", Adw.ResponseAppearance.SUGGESTED);
        dialog.set_default_response ("continue");
        dialog.set_close_response ("cancel");

        choose_preflight_dialog (dialog, (response) => {
            if (response == "continue") {
                on_continue ();
            } else if (on_cancel != null) {
                on_cancel ();
            }
        });
    }

    // ── Subtitles path ───────────────────────────────────────────────────────

    private void start_subtitle_extract (uint64 operation_id,
                                         string input_file,
                                         SubtitleStream stream,
                                         string output_path) {
        if (!is_pending_operation (ActiveOperation.SUBTITLE_EXTRACT, operation_id)) {
            return;
        }

        if (!subtitles_tab.start_extract (operation_id, input_file, stream, output_path)) {
            release_pending_operation (ActiveOperation.SUBTITLE_EXTRACT, operation_id, true);
            return;
        }

        activate_cancel (ActiveOperation.SUBTITLE_EXTRACT, operation_id);
    }

    private void start_subtitle_extract_all (uint64 operation_id,
                                             string input_file,
                                             string output_dir,
                                             string base_name) {
        if (!is_pending_operation (ActiveOperation.SUBTITLE_EXTRACT, operation_id)) {
            return;
        }

        if (!subtitles_tab.start_extract_all (
                operation_id, input_file, output_dir, base_name)) {
            release_pending_operation (ActiveOperation.SUBTITLE_EXTRACT, operation_id, true);
            return;
        }

        activate_cancel (ActiveOperation.SUBTITLE_EXTRACT, operation_id);
    }

    private void start_subtitle_apply (uint64 operation_id) {
        if (!is_pending_operation (ActiveOperation.SUBTITLE_APPLY, operation_id)) {
            return;
        }

        if (!subtitles_tab.can_apply ()) {
            status_area.set_status (
                "Load a file with subtitle tracks or add external subtitles first!",
                StatusIcon.WARNING_ICON, StatusIcon.WARNING_CSS);
            release_pending_operation (ActiveOperation.SUBTITLE_APPLY, operation_id, true);
            return;
        }

        if (subtitles_tab.is_burn_in_mode ()) {
            string input_file = subtitles_tab.get_input_file ();
            maybe_warn_implicit_depth_downgrade (input_file, () => {
                return subtitles_tab.get_selected_reencode_codec_tab ();
            }, () => {
                if (!is_pending_operation (ActiveOperation.SUBTITLE_APPLY, operation_id)) {
                    return;
                }

                if (subtitles_tab.will_use_svt_av1_burn_in ()) {
                    maybe_warn_svt_av1_chroma_downgrade (svt_tab, () => {
                        if (!is_pending_operation (ActiveOperation.SUBTITLE_APPLY, operation_id)) {
                            return;
                        }
                        continue_start_subtitle_apply (operation_id);
                    }, () => {
                        release_pending_operation (ActiveOperation.SUBTITLE_APPLY, operation_id, true);
                    });
                    return;
                }

                continue_start_subtitle_apply (operation_id);
            }, () => {
                release_pending_operation (ActiveOperation.SUBTITLE_APPLY, operation_id, true);
            });
            return;
        }

        continue_start_subtitle_apply (operation_id);
    }

    private void continue_start_subtitle_apply (uint64 operation_id) {
        continue_start_subtitle_apply_async.begin (operation_id);
    }

    private async void continue_start_subtitle_apply_async (uint64 operation_id) {
        if (!is_pending_operation (ActiveOperation.SUBTITLE_APPLY, operation_id)) {
            return;
        }

        var cancellable = begin_preflight_probe ();
        AudioCopyUnknownPreflightResult preflight_result =
            yield maybe_verify_unknown_audio_copy_compatibility (
                subtitles_tab.get_input_file (),
                subtitles_tab.get_selected_reencode_codec_tab (),
                cancellable
            );

        if (preflight_result == AudioCopyUnknownPreflightResult.CANCELLED) {
            finish_preflight_probe (cancellable);
            return;
        }

        if (preflight_result == AudioCopyUnknownPreflightResult.BLOCK) {
            finish_preflight_probe (cancellable);
            release_pending_operation (ActiveOperation.SUBTITLE_APPLY, operation_id, true);
            return;
        }

        finish_preflight_probe (cancellable);

        if (!is_pending_operation (ActiveOperation.SUBTITLE_APPLY, operation_id)) {
            return;
        }

        var settings = AppSettings.get_default ();
        string expected = subtitles_tab.get_expected_output_path ();

        if (settings.overwrite_enabled) {
            // Overwrite protection disabled — always proceed directly
            launch_subtitle_apply (operation_id, true);
        } else if (expected != "" && FileUtils.test (expected, FileTest.EXISTS)) {
            confirm_overwrite (expected, true,
                () => {
                    if (!is_pending_operation (ActiveOperation.SUBTITLE_APPLY, operation_id)) {
                        return;
                    }
                    launch_subtitle_apply (operation_id, true);
                },
                () => {
                    if (!is_pending_operation (ActiveOperation.SUBTITLE_APPLY, operation_id)) {
                        return;
                    }
                    launch_subtitle_apply (operation_id, false);
                },
                () => {
                    release_pending_operation (ActiveOperation.SUBTITLE_APPLY, operation_id, true);
                }
            );
        } else {
            launch_subtitle_apply (operation_id);
        }
    }

    // ── Audio extraction path ──────────────────────────────────────────────────

    private void start_audio_extract (uint64 operation_id) {
        if (!is_pending_operation (ActiveOperation.AUDIO_EXTRACT, operation_id)) {
            return;
        }

        string input_file = file_pickers.input_entry.get_text ();
        string output_folder = file_pickers.output_entry.get_text ();
        string expected = audio_tab.get_expected_output_path (input_file, output_folder);

        var settings = AppSettings.get_default ();

        if (settings.overwrite_enabled) {
            launch_audio_extract (input_file, output_folder, operation_id, true);
        } else if (expected != "" && FileUtils.test (expected, FileTest.EXISTS)) {
            confirm_overwrite (expected, true,
                () => {
                    if (!is_pending_operation (ActiveOperation.AUDIO_EXTRACT, operation_id))
                        return;
                    launch_audio_extract (input_file, output_folder, operation_id, true);
                },
                () => {
                    if (!is_pending_operation (ActiveOperation.AUDIO_EXTRACT, operation_id))
                        return;
                    launch_audio_extract (input_file, output_folder, operation_id, false);
                },
                () => {
                    release_pending_operation (ActiveOperation.AUDIO_EXTRACT, operation_id, true);
                }
            );
        } else {
            launch_audio_extract (input_file, output_folder, operation_id);
        }
    }

    private void launch_audio_extract (string input_file, string output_folder,
                                        uint64 operation_id,
                                        bool allow_overwrite = false) {
        if (!is_pending_operation (ActiveOperation.AUDIO_EXTRACT, operation_id))
            return;

        if (!audio_tab.start_extract (input_file, output_folder,
                                       status_area, console_tab, operation_id,
                                       allow_overwrite)) {
            release_pending_operation (ActiveOperation.AUDIO_EXTRACT, operation_id, true);
            return;
        }

        activate_cancel (ActiveOperation.AUDIO_EXTRACT, operation_id);
    }

    private void start_audio_extract_all (uint64 operation_id) {
        if (!is_pending_operation (ActiveOperation.AUDIO_EXTRACT, operation_id)) {
            return;
        }

        string input_file = file_pickers.input_entry.get_text ();
        string output_folder = file_pickers.output_entry.get_text ();

        // Extract All produces multiple files with track-number suffixes;
        // check the first track's expected path as a representative.
        string expected = audio_tab.get_expected_extract_all_path (input_file, output_folder);

        var settings = AppSettings.get_default ();

        if (settings.overwrite_enabled) {
            launch_audio_extract_all (input_file, output_folder, operation_id, true);
        } else if (expected != "" && FileUtils.test (expected, FileTest.EXISTS)) {
            confirm_overwrite (expected, true,
                () => {
                    if (!is_pending_operation (ActiveOperation.AUDIO_EXTRACT, operation_id))
                        return;
                    launch_audio_extract_all (input_file, output_folder, operation_id, true);
                },
                () => {
                    if (!is_pending_operation (ActiveOperation.AUDIO_EXTRACT, operation_id))
                        return;
                    launch_audio_extract_all (input_file, output_folder, operation_id, false);
                },
                () => {
                    release_pending_operation (ActiveOperation.AUDIO_EXTRACT, operation_id, true);
                }
            );
        } else {
            launch_audio_extract_all (input_file, output_folder, operation_id);
        }
    }

    private void launch_audio_extract_all (string input_file, string output_folder,
                                            uint64 operation_id,
                                            bool allow_overwrite = false) {
        if (!is_pending_operation (ActiveOperation.AUDIO_EXTRACT, operation_id))
            return;

        if (!audio_tab.start_extract_all (input_file, output_folder,
                                           status_area, console_tab, operation_id,
                                           allow_overwrite)) {
            release_pending_operation (ActiveOperation.AUDIO_EXTRACT, operation_id, true);
            return;
        }

        activate_cancel (ActiveOperation.AUDIO_EXTRACT, operation_id);
    }

    // ── Audio removal path ───────────────────────────────────────────────────

    private void start_audio_remove (uint64 operation_id) {
        if (!is_pending_operation (ActiveOperation.AUDIO_REMOVE, operation_id))
            return;

        string input_file = file_pickers.input_entry.get_text ();
        string output_folder = file_pickers.output_entry.get_text ();
        string expected = audio_tab.get_expected_remove_output_path (
            input_file, output_folder);

        var settings = AppSettings.get_default ();

        if (settings.overwrite_enabled) {
            launch_audio_remove (input_file, output_folder, operation_id, true);
        } else if (expected != "" && FileUtils.test (expected, FileTest.EXISTS)) {
            confirm_overwrite (expected, true,
                () => {
                    if (!is_pending_operation (ActiveOperation.AUDIO_REMOVE, operation_id))
                        return;
                    launch_audio_remove (input_file, output_folder, operation_id, true);
                },
                () => {
                    if (!is_pending_operation (ActiveOperation.AUDIO_REMOVE, operation_id))
                        return;
                    launch_audio_remove (input_file, output_folder, operation_id, false);
                },
                () => {
                    release_pending_operation (ActiveOperation.AUDIO_REMOVE, operation_id, true);
                }
            );
        } else {
            launch_audio_remove (input_file, output_folder, operation_id);
        }
    }

    private void launch_audio_remove (string input_file, string output_folder,
                                       uint64 operation_id,
                                       bool allow_overwrite = false) {
        if (!is_pending_operation (ActiveOperation.AUDIO_REMOVE, operation_id))
            return;

        if (!audio_tab.start_remove (input_file, output_folder,
                                      status_area, console_tab, operation_id,
                                      allow_overwrite)) {
            release_pending_operation (ActiveOperation.AUDIO_REMOVE, operation_id, true);
            return;
        }

        activate_cancel (ActiveOperation.AUDIO_REMOVE, operation_id);
    }

    // ── Audio add path ───────────────────────────────────────────────────────

    private void start_audio_add (uint64 operation_id) {
        if (!is_pending_operation (ActiveOperation.AUDIO_ADD, operation_id))
            return;

        string input_file = file_pickers.input_entry.get_text ();
        string output_folder = file_pickers.output_entry.get_text ();
        string expected = audio_tab.get_expected_add_audio_output_path (
            input_file, output_folder);

        var settings = AppSettings.get_default ();

        if (settings.overwrite_enabled) {
            launch_audio_add (input_file, output_folder, operation_id, true);
        } else if (expected != "" && FileUtils.test (expected, FileTest.EXISTS)) {
            confirm_overwrite (expected, true,
                () => {
                    if (!is_pending_operation (ActiveOperation.AUDIO_ADD, operation_id))
                        return;
                    launch_audio_add (input_file, output_folder, operation_id, true);
                },
                () => {
                    if (!is_pending_operation (ActiveOperation.AUDIO_ADD, operation_id))
                        return;
                    launch_audio_add (input_file, output_folder, operation_id, false);
                },
                () => {
                    release_pending_operation (ActiveOperation.AUDIO_ADD, operation_id, true);
                }
            );
        } else {
            launch_audio_add (input_file, output_folder, operation_id);
        }
    }

    private void launch_audio_add (string input_file, string output_folder,
                                    uint64 operation_id,
                                    bool allow_overwrite = false) {
        if (!is_pending_operation (ActiveOperation.AUDIO_ADD, operation_id))
            return;

        if (!audio_tab.start_add_audio (input_file, output_folder,
                                         status_area, console_tab, operation_id,
                                         allow_overwrite)) {
            release_pending_operation (ActiveOperation.AUDIO_ADD, operation_id, true);
            return;
        }

        activate_cancel (ActiveOperation.AUDIO_ADD, operation_id);
    }

    // ── Audio reorder path ───────────────────────────────────────────────────

    private void start_audio_reorder (uint64 operation_id) {
        if (!is_pending_operation (ActiveOperation.AUDIO_REORDER, operation_id))
            return;

        string input_file = file_pickers.input_entry.get_text ();
        string output_folder = file_pickers.output_entry.get_text ();
        string expected = audio_tab.get_expected_reorder_output_path (
            input_file, output_folder);

        var settings = AppSettings.get_default ();

        if (settings.overwrite_enabled) {
            launch_audio_reorder (input_file, output_folder, operation_id, true);
        } else if (expected != "" && FileUtils.test (expected, FileTest.EXISTS)) {
            confirm_overwrite (expected, true,
                () => {
                    if (!is_pending_operation (ActiveOperation.AUDIO_REORDER, operation_id))
                        return;
                    launch_audio_reorder (input_file, output_folder, operation_id, true);
                },
                () => {
                    if (!is_pending_operation (ActiveOperation.AUDIO_REORDER, operation_id))
                        return;
                    launch_audio_reorder (input_file, output_folder, operation_id, false);
                },
                () => {
                    release_pending_operation (ActiveOperation.AUDIO_REORDER, operation_id, true);
                }
            );
        } else {
            launch_audio_reorder (input_file, output_folder, operation_id);
        }
    }

    private void launch_audio_reorder (string input_file, string output_folder,
                                        uint64 operation_id,
                                        bool allow_overwrite = false) {
        if (!is_pending_operation (ActiveOperation.AUDIO_REORDER, operation_id))
            return;

        if (!audio_tab.start_reorder (input_file, output_folder,
                                       status_area, console_tab, operation_id,
                                       allow_overwrite)) {
            release_pending_operation (ActiveOperation.AUDIO_REORDER, operation_id, true);
            return;
        }

        activate_cancel (ActiveOperation.AUDIO_REORDER, operation_id);
    }

    // ── Crop & Trim path ─────────────────────────────────────────────────────

    private void start_trim_operation (TrimTab trim,
                                       string input_file,
                                       uint64 operation_id) {
        if (!is_pending_operation (ActiveOperation.TRIMMING, operation_id)) {
            return;
        }

        if (!trim.will_reencode_output ()) {
            continue_start_trim_operation (trim, input_file, operation_id);
            return;
        }

        maybe_warn_implicit_depth_downgrade (input_file, () => {
            return trim.get_selected_reencode_codec_tab ();
        }, () => {
            if (!is_pending_operation (ActiveOperation.TRIMMING, operation_id)) {
                return;
            }

            if (trim.will_use_svt_av1_reencode ()) {
                maybe_warn_svt_av1_chroma_downgrade (svt_tab, () => {
                    if (!is_pending_operation (ActiveOperation.TRIMMING, operation_id)) {
                        return;
                    }
                    continue_start_trim_operation (trim, input_file, operation_id);
                }, () => {
                    release_pending_operation (ActiveOperation.TRIMMING, operation_id, true);
                });
                return;
            }

            continue_start_trim_operation (trim, input_file, operation_id);
        }, () => {
            release_pending_operation (ActiveOperation.TRIMMING, operation_id, true);
        });
    }

    private void continue_start_trim_operation (TrimTab trim,
                                                string input_file,
                                                uint64 operation_id) {
        continue_start_trim_operation_async.begin (trim, input_file, operation_id);
    }

    private async void continue_start_trim_operation_async (TrimTab trim,
                                                            string input_file,
                                                            uint64 operation_id) {
        if (!is_pending_operation (ActiveOperation.TRIMMING, operation_id)) {
            return;
        }

        var cancellable = begin_preflight_probe ();
        AudioCopyUnknownPreflightResult preflight_result =
            yield maybe_verify_unknown_audio_copy_compatibility (
                input_file,
                trim.get_selected_reencode_codec_tab (),
                cancellable
            );

        if (preflight_result == AudioCopyUnknownPreflightResult.CANCELLED) {
            finish_preflight_probe (cancellable);
            return;
        }

        if (preflight_result == AudioCopyUnknownPreflightResult.BLOCK) {
            finish_preflight_probe (cancellable);
            release_pending_operation (ActiveOperation.TRIMMING, operation_id, true);
            return;
        }

        string out_folder = file_pickers.output_entry.get_text ();

        // Resolve the naming-mode name once for the whole export. Random mints
        // a new token per call and Date reads the clock, so resolving it per
        // segment would scatter one run across unrelated names — and the
        // overwrite check below has to be testing the path that actually gets
        // written. Inside the preflight window because Metadata mode probes the
        // source title, which must not block the UI thread.
        string output_base = yield ConversionUtils.resolve_output_base_name_async (
            input_file, cancellable);

        finish_preflight_probe (cancellable);

        if (cancellable.is_cancelled ()) {
            return;
        }

        if (!is_pending_operation (ActiveOperation.TRIMMING, operation_id)) {
            return;
        }

        string expected = trim.get_expected_output_path (
            input_file, out_folder, output_base);

        var settings = AppSettings.get_default ();

        if (settings.overwrite_enabled) {
            // Overwrite protection disabled — always proceed directly
            launch_trim_export (
                trim,
                input_file,
                out_folder,
                operation_id,
                TrimOutputConflictPolicy.OVERWRITE,
                output_base
            );
        } else if (expected != "" && FileUtils.test (expected, FileTest.EXISTS)) {
            confirm_overwrite (expected, true,
                () => {
                    if (!is_pending_operation (ActiveOperation.TRIMMING, operation_id)) {
                        return;
                    }
                    launch_trim_export (
                        trim,
                        input_file,
                        out_folder,
                        operation_id,
                        TrimOutputConflictPolicy.OVERWRITE,
                        output_base
                    );
                },
                () => {
                    if (!is_pending_operation (ActiveOperation.TRIMMING, operation_id)) {
                        return;
                    }
                    launch_trim_export (
                        trim,
                        input_file,
                        out_folder,
                        operation_id,
                        TrimOutputConflictPolicy.AUTO_RENAME,
                        output_base
                    );
                },
                () => {
                    release_pending_operation (ActiveOperation.TRIMMING, operation_id, true);
                }
            );
        } else {
            launch_trim_export (
                trim,
                input_file,
                out_folder,
                operation_id,
                TrimOutputConflictPolicy.OVERWRITE,
                output_base
            );
        }
    }

    // ── Normal codec conversion path ─────────────────────────────────────────

    private void start_codec_conversion (string input_file,
                                         ICodecTab codec_tab,
                                         uint64 operation_id) {
        BaseCodecTab? base_codec_tab = codec_tab as BaseCodecTab;
        maybe_warn_implicit_depth_downgrade (input_file, () => {
            return base_codec_tab;
        }, () => {
            if (!is_pending_operation (ActiveOperation.CONVERTING, operation_id)) {
                return;
            }

            if (codec_tab is SvtAv1Tab) {
                maybe_warn_svt_av1_chroma_downgrade (svt_tab, () => {
                    if (!is_pending_operation (ActiveOperation.CONVERTING, operation_id)) {
                        return;
                    }
                    continue_start_codec_conversion (input_file, codec_tab, operation_id);
                }, () => {
                    release_pending_operation (ActiveOperation.CONVERTING, operation_id, true);
                });
                return;
            }

            continue_start_codec_conversion (input_file, codec_tab, operation_id);
        }, () => {
            release_pending_operation (ActiveOperation.CONVERTING, operation_id, true);
        });
    }

    private void continue_start_codec_conversion (string input_file,
                                                  ICodecTab codec_tab,
                                                  uint64 operation_id) {
        continue_start_codec_conversion_async.begin (input_file, codec_tab, operation_id);
    }

    private async void continue_start_codec_conversion_async (string input_file,
                                                              ICodecTab codec_tab,
                                                              uint64 operation_id) {
        if (!is_pending_operation (ActiveOperation.CONVERTING, operation_id)) {
            return;
        }

        ICodecBuilder builder = codec_tab.get_codec_builder ();
        var cancellable = begin_preflight_probe ();
        AudioCopyUnknownPreflightResult preflight_result =
            yield maybe_verify_unknown_audio_copy_compatibility (
                input_file, codec_tab as BaseCodecTab, cancellable);

        if (preflight_result == AudioCopyUnknownPreflightResult.CANCELLED) {
            finish_preflight_probe (cancellable);
            return;
        }

        if (preflight_result == AudioCopyUnknownPreflightResult.BLOCK) {
            finish_preflight_probe (cancellable);
            release_pending_operation (ActiveOperation.CONVERTING, operation_id, true);
            return;
        }

        string output_file = yield Converter.compute_output_path_async (
            input_file,
            file_pickers.output_entry.get_text (),
            builder,
            codec_tab,
            cancellable
        );
        finish_preflight_probe (cancellable);

        if (cancellable.is_cancelled ()) {
            return;
        }

        if (!is_pending_operation (ActiveOperation.CONVERTING, operation_id)) {
            return;
        }

        var settings = AppSettings.get_default ();

        if (settings.overwrite_enabled) {
            // Overwrite protection disabled — always proceed directly
            begin_conversion (input_file, output_file, codec_tab, builder, operation_id);
        } else if (FileUtils.test (output_file, FileTest.EXISTS)) {
            confirm_overwrite (output_file, true,
                () => {
                    if (!is_pending_operation (ActiveOperation.CONVERTING, operation_id)) {
                        return;
                    }
                    begin_conversion (input_file, output_file, codec_tab, builder, operation_id);
                },
                () => {
                    if (!is_pending_operation (ActiveOperation.CONVERTING, operation_id)) {
                        return;
                    }
                    string? unique = Converter.find_unique_path (output_file);
                    if (unique == null || unique.length == 0) {
                        status_area.set_status ("Could not derive a unique output filename.",
                            StatusIcon.WARNING_ICON, StatusIcon.WARNING_CSS);
                        release_pending_operation (ActiveOperation.CONVERTING, operation_id, true);
                        return;
                    }
                    begin_conversion (input_file, unique, codec_tab, builder, operation_id);
                },
                () => {
                    release_pending_operation (ActiveOperation.CONVERTING, operation_id, true);
                }
            );
        } else {
            begin_conversion (input_file, output_file, codec_tab, builder, operation_id);
        }
    }

    private void begin_conversion (string input_file,
                                   string output_file,
                                   ICodecTab codec_tab,
                                   ICodecBuilder builder,
                                   uint64 operation_id) {
        if (!is_pending_operation (ActiveOperation.CONVERTING, operation_id)) {
            return;
        }

        if (!converter.start_conversion (
                input_file, output_file, codec_tab, builder, operation_id)) {
            release_pending_operation (ActiveOperation.CONVERTING, operation_id, true);
            return;
        }

        activate_cancel (ActiveOperation.CONVERTING, operation_id);
    }

    private async AudioCopyUnknownPreflightResult maybe_verify_unknown_audio_copy_compatibility (
        string input_file,
        BaseCodecTab? codec_tab,
        Cancellable cancellable) {
        if (!AppSettings.get_default ().verify_unknown_audio_copy_preflight) {
            return AudioCopyUnknownPreflightResult.PROCEED;
        }

        if (codec_tab == null || codec_tab.strips_optimized_audio (input_file)) {
            return AudioCopyUnknownPreflightResult.PROCEED;
        }

        string container = codec_tab.get_container ();
        AudioSettings audio_settings = codec_tab.audio_settings;
        if (!audio_settings.should_verify_unknown_audio_copy_compatibility (container)) {
            return AudioCopyUnknownPreflightResult.PROCEED;
        }

        string previous_text, previous_icon, previous_css;
        status_area.get_full_status_snapshot (out previous_text, out previous_icon, out previous_css);
        string verification_status = "Verifying audio copy compatibility before conversion...";
        status_area.set_status (verification_status,
            StatusIcon.WAITING_ICON, StatusIcon.WAITING_CSS);

        var all_streams_result =
            yield FfprobeUtils.probe_all_audio_streams_async (input_file, cancellable);

        if (cancellable.is_cancelled ()) {
            return AudioCopyUnknownPreflightResult.CANCELLED;
        }

        // Build an AudioStreamProbeResult from the all-streams probe
        // so the existing codec-tab pipeline stays in sync.
        var audio_probe = new AudioStreamProbeResult ();
        if (!all_streams_result.success) {
            audio_probe.presence = MediaStreamPresence.ERROR;
        } else if (all_streams_result.streams.length == 0) {
            audio_probe.presence = MediaStreamPresence.ABSENT;
        } else {
            var primary = all_streams_result.streams[0];
            audio_probe.presence = MediaStreamPresence.PRESENT;
            audio_probe.codec_name = primary.codec_name;
            audio_probe.channels = primary.channels;
            audio_probe.sample_fmt = primary.sample_fmt;
            audio_probe.bits_per_raw_sample = primary.bits_per_raw_sample;

            AudioSourceInfo[] sources = {};
            for (int i = 0; i < all_streams_result.streams.length; i++) {
                sources += AudioSourceLogic.from_stream_info (all_streams_result.streams[i]);
            }
            audio_probe.all_sources = sources;
        }

        controller.apply_codec_audio_probe_result (audio_probe);

        switch (audio_probe.presence) {
            case MediaStreamPresence.PRESENT:
                string incompatible_codec;
                var primary_source = AudioSourceLogic.from_probe_result (audio_probe);
                AudioSettingsSnapshot audio_snapshot = audio_settings.snapshot_settings ();
                bool all_ok = AudioCompatibilityLogic.container_supports_audio_copy_for_selection (
                    container,
                    primary_source,
                    audio_probe.all_sources,
                    audio_snapshot.preserve_all_audio_tracks,
                    out incompatible_codec
                );
                if (!all_ok) {
                    string fallback_codec =
                        AudioSettings.get_copy_fallback_codec_for_container (container);
                    string container_label = container.up ();
                    string codec_label = incompatible_codec.length > 0
                        ? incompatible_codec.up () : "source";
                    status_area.set_status (
                        "%s audio cannot be copied into %s. Switched audio to %s."
                        .printf (codec_label, container_label, fallback_codec),
                        StatusIcon.NOTICE_ICON, StatusIcon.NOTICE_CSS
                    );
                    console_tab.add_line (
                        "[Audio] Verified %s audio is incompatible with %s copy; switched to %s."
                        .printf (codec_label, container_label, fallback_codec)
                    );
                } else {
                    status_area.replace_status_if_current (
                        verification_status, previous_text, previous_icon, previous_css);
                }
                return AudioCopyUnknownPreflightResult.PROCEED;
            case MediaStreamPresence.ABSENT:
                status_area.set_status (
                    "No audio stream was found during final verification. Continuing without audio.",
                    StatusIcon.NOTICE_ICON, StatusIcon.NOTICE_CSS
                );
                console_tab.add_line (
                    "[Audio] Final compatibility check found no audio stream; conversion will continue without audio."
                );
                return AudioCopyUnknownPreflightResult.PROCEED;
            case MediaStreamPresence.ERROR:
                string fallback_codec =
                    AudioSettings.get_copy_fallback_codec_for_container (container);
                status_area.set_status (
                    "Audio verification failed while probing the source. Select %s manually or try again."
                    .printf (fallback_codec),
                    StatusIcon.WARNING_ICON, StatusIcon.WARNING_CSS
                );
                console_tab.add_line (
                    "[Audio] Final compatibility check failed while probing the source audio stream."
                );
                return AudioCopyUnknownPreflightResult.BLOCK;
            case MediaStreamPresence.UNKNOWN:
            default:
                string fallback_codec =
                    AudioSettings.get_copy_fallback_codec_for_container (container);
                status_area.set_status (
                    "Unable to verify whether source audio can be copied into %s. Select %s manually or try again."
                    .printf (container.up (), fallback_codec),
                    StatusIcon.WARNING_ICON, StatusIcon.WARNING_CSS
                );
                console_tab.add_line (
                    "[Audio] Final compatibility check could not verify whether source audio can be copied into %s."
                    .printf (container.up ())
                );
                return AudioCopyUnknownPreflightResult.BLOCK;
        }
    }

    // ═════════════════════════════════════════════════════════════════════════
    //  UNIFIED OVERWRITE DIALOG
    //
    //
    //   • offer_rename = true  → Cancel / Auto-Rename / Overwrite
    //   • offer_rename = false → Cancel / Overwrite
    //
    //  Callers pass callbacks for what should happen on each choice.
    // ═════════════════════════════════════════════════════════════════════════

    private delegate void OverwriteCallback ();

    private void confirm_overwrite (string output_path,
                                    bool offer_rename,
                                    owned OverwriteCallback on_overwrite,
                                    owned OverwriteCallback? on_rename = null,
                                    owned OverwriteCallback? on_cancel = null) {
        string basename = Path.get_basename (output_path);

        var dialog = new Adw.AlertDialog (
            "File Already Exists",
            @"\"$basename\" already exists in the output folder.\n\nWhat would you like to do?"
        );

        dialog.add_response ("cancel", "Cancel");

        if (offer_rename) {
            dialog.add_response ("rename", "Auto-Rename");
            dialog.set_response_appearance ("rename", Adw.ResponseAppearance.SUGGESTED);
            dialog.set_default_response ("rename");
        } else {
            dialog.set_default_response ("cancel");
        }

        dialog.add_response ("overwrite", "Overwrite");
        dialog.set_response_appearance ("overwrite", Adw.ResponseAppearance.DESTRUCTIVE);
        dialog.set_close_response ("cancel");

        choose_preflight_dialog (dialog, (response) => {
            if (response == "overwrite") {
                on_overwrite ();
            } else if (response == "rename" && on_rename != null) {
                on_rename ();
            } else if (on_cancel != null) {
                on_cancel ();
            }
        });
    }

    // ═════════════════════════════════════════════════════════════════════════
    //  OPERATION LIFECYCLE HELPERS
    // ═════════════════════════════════════════════════════════════════════════

    private void launch_subtitle_apply (uint64 operation_id,
                                        bool allow_overwrite = false) {
        if (!is_pending_operation (ActiveOperation.SUBTITLE_APPLY, operation_id)) {
            return;
        }

        if (!subtitles_tab.start_apply (operation_id, allow_overwrite)) {
            release_pending_operation (ActiveOperation.SUBTITLE_APPLY, operation_id, true);
            return;
        }

        activate_cancel (ActiveOperation.SUBTITLE_APPLY, operation_id);
    }

    private void launch_trim_export (TrimTab trim,
                                     string input_file,
                                     string output_folder,
                                     uint64 operation_id,
                                     TrimOutputConflictPolicy output_policy,
                                     string output_base = "") {
        if (!is_pending_operation (ActiveOperation.TRIMMING, operation_id)) {
            return;
        }

        if (!trim.start_trim_export (
                input_file,
                output_folder,
                status_area,
                console_tab,
                operation_id,
                output_policy,
                output_base)) {
            release_pending_operation (ActiveOperation.TRIMMING, operation_id, true);
            return;
        }

        activate_cancel (ActiveOperation.TRIMMING, operation_id);
    }

    private uint64 reserve_operation_id () {
        return next_operation_id++;
    }

    private void choose_preflight_dialog (Adw.AlertDialog dialog,
                                          owned DialogResponseCallback on_response) {
        var cancellable = new Cancellable ();
        active_preflight_dialog = dialog;
        active_preflight_dialog_cancellable = cancellable;

        dialog.choose.begin (this, cancellable, (obj, res) => {
            if (active_preflight_dialog == dialog
                && active_preflight_dialog_cancellable == cancellable) {
                active_preflight_dialog = null;
                active_preflight_dialog_cancellable = null;
            }

            string response = dialog.choose.end (res);
            on_response (response);
        });
    }

    private void dismiss_active_preflight_dialog () {
        Adw.AlertDialog? dialog = active_preflight_dialog;

        active_preflight_dialog_cancellable = null;
        active_preflight_dialog = null;

        if (dialog != null) {
            dialog.force_close ();
        }
    }

    private Cancellable begin_preflight_probe () {
        cancel_active_preflight_probe ();
        var cancellable = new Cancellable ();
        active_preflight_probe_cancellable = cancellable;
        return cancellable;
    }

    private void finish_preflight_probe (Cancellable cancellable) {
        if (active_preflight_probe_cancellable == cancellable) {
            active_preflight_probe_cancellable = null;
        }
    }

    private void cancel_active_preflight_probe () {
        Cancellable? cancellable = active_preflight_probe_cancellable;
        active_preflight_probe_cancellable = null;

        if (cancellable != null) {
            cancellable.cancel ();
        }
    }

    private bool reserve_pending_operation (ActiveOperation operation,
                                            out uint64 operation_id) {
        operation_id = 0;

        if (!can_start_primary_operation ()
                || (file_pickers.kind == InputSourceKind.FOLDER
                    && operation != ActiveOperation.BULK_CONVERTING)) {
            return false;
        }

        operation_id = reserve_operation_id ();
        current_operation = operation;
        active_operation_id = operation_id;
        operation_launch_pending = true;
        update_subtitle_operation_lock ();
        update_cancel_button_state ();
        update_convert_sensitivity ();
        operation_state_changed (false);
        return true;
    }

    private bool is_pending_operation (ActiveOperation operation, uint64 operation_id) {
        return operation_launch_pending
            && current_operation == operation
            && active_operation_id == operation_id;
    }

    private bool release_pending_operation (ActiveOperation operation,
                                            uint64 operation_id,
                                            bool drain_auto_convert_queue) {
        if (!is_pending_operation (operation, operation_id)) {
            return false;
        }

        reset_tracked_operation_state ();

        if (drain_auto_convert_queue) {
            drain_pending_auto_convert ();
        }

        return true;
    }

    /** Record the active operation and update the Cancel button. */
    private void activate_cancel (ActiveOperation operation, uint64 operation_id) {
        current_operation = operation;
        active_operation_id = operation_id;
        operation_launch_pending = false;
        update_subtitle_operation_lock ();
        update_cancel_button_state ();
        update_convert_sensitivity ();
    }

    private bool complete_tracked_operation (ActiveOperation operation,
                                             uint64 operation_id,
                                             bool drain_auto_convert_queue) {
        if (current_operation != operation || active_operation_id != operation_id) {
            return false;
        }

        reset_tracked_operation_state ();

        if (drain_auto_convert_queue) {
            drain_pending_auto_convert ();
        }

        return true;
    }

    private void reset_tracked_operation_state () {
        // An operation that just ended has dropped its buffers (and, for the
        // Smart Optimizer, its sample data). Coalesced, and a no-op below the
        // RSS gate.
        if (current_operation != ActiveOperation.IDLE)
            HeapTrim.request (true);
        current_operation = ActiveOperation.IDLE;
        active_operation_id = 0;
        operation_launch_pending = false;
        update_subtitle_operation_lock ();
        update_cancel_button_state ();
        update_convert_sensitivity ();
        operation_state_changed (true);
    }

    private void maybe_finish_close_after_cancellation () {
        if (!close_after_cancellation) {
            return;
        }

        if (current_operation != ActiveOperation.IDLE || smart_optimizer_active) {
            return;
        }

        close_after_cancellation = false;
        bulk_playback.shutdown ();
        if (bulk_preview_cancel != null) bulk_preview_cancel.cancel ();
        cancel_collage_for_close ();
        destroy ();
    }

    /**
     * A collage runs outside the single-operation model, so it never blocks
     * this window from closing. Nothing reaps the FFmpeg child once this
     * process is gone, so stop it on the way out rather than orphaning it.
     */
    private void cancel_collage_for_close () {
        if (collage_window != null && collage_window.is_generating ()) {
            collage_window.cancel_active_collage ();
        }
    }

    private void update_cancel_button_state () {
        cancel_button.set_sensitive (
            smart_optimizer_active
            || current_operation != ActiveOperation.IDLE
        );
    }

    private void update_subtitle_operation_lock () {
        subtitles_tab.set_operation_locked (current_operation != ActiveOperation.IDLE);
    }

    /** If Smart Optimizer queued an auto-convert while busy, start it now. */
    private void drain_pending_auto_convert () {
        string? codec = pending_auto_convert_codec;
        if (codec == null) return;

        if (!can_start_primary_operation ()) {
            return;
        }

        pending_auto_convert_codec = null;
        view_stack.set_visible_child_name (codec);
        on_convert_clicked ();
    }

    // ═════════════════════════════════════════════════════════════════════════
    //  USER ACTIONS — Cancel
    //
    //  Dispatches to the correct cancel target for the tracked operation.
    // ═════════════════════════════════════════════════════════════════════════

    private void on_cancel_clicked () {
        string? message = cancel_current_operation ();
        if (message != null) {
            status_area.set_status (message,
                StatusIcon.CANCELLED_ICON, StatusIcon.CANCELLED_CSS);
            console_tab.add_line (message);
        }
    }

    /**
     * Cancel whatever operation is currently running.
     * Returns a status message describing what was cancelled, or null if idle.
     */
    private string? cancel_current_operation () {
        string? message = null;
        bool should_release_operation = true;

        cancel_active_preflight_probe ();
        dismiss_active_preflight_dialog ();

        if (operation_launch_pending) {
            // Invalidate CombineWindow's pending reservation so the async
            // overwrite-dialog callback won't launch a stale combine.
            if (current_operation == ActiveOperation.COMBINING && combine_window != null) {
                combine_window.cancel_pending_combine ();
            }
            message = @"Pending $(get_operation_label (current_operation)) cancelled by user.";
        } else {
            switch (current_operation) {
                case ActiveOperation.SUBTITLE_EXTRACT:
                case ActiveOperation.SUBTITLE_APPLY:
                    subtitles_tab.cancel_operation ();
                    message = "Subtitle operation cancelled by user.";
                    should_release_operation = false;
                    break;

                case ActiveOperation.TRIMMING:
                    trim_tab.cancel_trim ();
                    message = "Export cancelled by user.";
                    should_release_operation = false;
                    break;

                case ActiveOperation.BULK_CONVERTING:
                    bulk_controller.cancel ();
                    message = "Stopping folder conversion and cleaning up…";
                    should_release_operation = false;
                    break;

                case ActiveOperation.CONVERTING:
                    converter.cancel ();
                    should_release_operation = false;
                    break;

                case ActiveOperation.COMBINING:
                    if (combine_window != null) {
                        combine_window.cancel_combine ();
                    }
                    message = "Combine cancelled by user.";
                    should_release_operation = false;
                    break;

                case ActiveOperation.AUDIO_EXTRACT:
                    audio_tab.cancel_extract ();
                    message = "Audio extraction cancelled by user.";
                    should_release_operation = false;
                    break;

                case ActiveOperation.AUDIO_REMOVE:
                    audio_tab.cancel_extract ();
                    message = "Audio removal cancelled by user.";
                    should_release_operation = false;
                    break;

                case ActiveOperation.AUDIO_ADD:
                    audio_tab.cancel_extract ();
                    message = "Audio muxing cancelled by user.";
                    should_release_operation = false;
                    break;

                case ActiveOperation.AUDIO_REORDER:
                    audio_tab.cancel_extract ();
                    message = "Audio reorder cancelled by user.";
                    should_release_operation = false;
                    break;

                default:
                    break;
            }
        }

        // Always cancel the optimizer too — it can run alongside other operations.
        if (smart_optimizer_active) {
            controller.cancel_smart_optimizer ();
            if (message == null && current_operation == ActiveOperation.IDLE) {
                message = "Smart Optimizer cancelled by user.";
            }
        }

        if (should_release_operation) {
            reset_tracked_operation_state ();
        }
        pending_auto_convert_codec = null;
        return message;
    }

    // ═════════════════════════════════════════════════════════════════════════
    //  COMBINE VIDEOS — Lazy-create CombineWindow from hamburger menu action
    // ═════════════════════════════════════════════════════════════════════════

    private void on_combine_videos_action (GLib.Variant? parameter) {
        if (file_pickers.kind == InputSourceKind.FOLDER || !can_start_primary_operation ()) {
            status_area.set_status ("Choose a single file and finish the current operation before combining videos.",
                StatusIcon.WARNING_ICON, StatusIcon.WARNING_CSS);
            return;
        }
        if (combine_window == null) {
            combine_window = new CombineWindow (
                svt_tab, x265_tab, x264_tab, vp9_tab,
                general_tab,
                () => {
                    return file_pickers.output_entry.get_text ();
                },
                status_area,
                console_tab,
                (out operation_id) => {
                    return reserve_pending_operation (ActiveOperation.COMBINING, out operation_id);
                },
                this
            );

            // Wire operation lifecycle signals
            combine_window.combine_started.connect ((operation_id) => {
                activate_cancel (ActiveOperation.COMBINING, operation_id);
            });
            combine_window.combine_succeeded.connect ((operation_id, result) => {
                if (!complete_tracked_operation (
                        ActiveOperation.COMBINING, operation_id, true)) {
                    return;
                }
                post_success_toast ("Combine complete", result);
                controller.apply_operation_output (result);
                maybe_finish_close_after_cancellation ();
            });
            combine_window.combine_failed.connect ((operation_id, message) => {
                complete_tracked_operation_with_close (
                    ActiveOperation.COMBINING, operation_id, true);
            });
            combine_window.combine_cancelled.connect ((operation_id, cancel_message) => {
                if (!complete_tracked_operation_with_close (
                        ActiveOperation.COMBINING, operation_id, true)) {
                    return;
                }
                status_area.set_status (
                    @"Combine cancelled.\n$cancel_message",
                    StatusIcon.CANCELLED_ICON,
                    StatusIcon.CANCELLED_CSS
                );
            });

            // Clear reference when the window is closing
            combine_window.window_closing.connect (() => {
                file_pickers.set_input_locked_for_combine (false);
                combine_window = null;
            });
        }

        file_pickers.set_input_locked_for_combine (true);
        combine_window.present ();
    }

    // ═════════════════════════════════════════════════════════════════════════
    //  GENERATE COLLAGE — Lazy-create CollageWindow from hamburger menu action
    //
    //  Deliberately outside the single-operation model the other windows join:
    //  a collage only reads its source and writes a PNG beside it, so there is
    //  nothing for it to contend with in a running encode.
    // ═════════════════════════════════════════════════════════════════════════

    private void on_generate_collage_action (GLib.Variant? parameter) {
        if (file_pickers.kind == InputSourceKind.FOLDER
                || current_operation == ActiveOperation.BULK_CONVERTING) {
            status_area.set_status ("Choose a single file before opening the collage tool.",
                StatusIcon.WARNING_ICON, StatusIcon.WARNING_CSS);
            return;
        }
        if (collage_window == null) {
            collage_window = new CollageWindow (console_tab, this);
            collage_window.window_closing.connect (() => {
                collage_window = null;
            });
        }

        collage_window.present ();
    }

    // ═════════════════════════════════════════════════════════════════════════
    //  CLOSE REQUEST — Prevent orphaned FFmpeg processes
    //
    //  If an operation is running, intercept the window close, present a
    //  confirmation dialog, and only close after cancellation completes.
    //  When idle, allow the close immediately.
    // ═════════════════════════════════════════════════════════════════════════

    private bool on_close_request () {
        if (close_after_cancellation) {
            return true;
        }

        if (current_operation == ActiveOperation.IDLE && !smart_optimizer_active) {
            bulk_playback.shutdown ();
            if (bulk_preview_cancel != null) bulk_preview_cancel.cancel ();
            trim_tab.close_popout ();
            audio_tab.cleanup_player ();
            cancel_collage_for_close ();
            return false;  // No operation running — allow close
        }

        // Prevent stacking multiple confirmation dialogs
        if (close_dialog_open) return true;
        close_dialog_open = true;

        string operation_label = get_operation_label (
            current_operation,
            smart_optimizer_active ? "optimization" : "operation");

        var dialog = new Adw.AlertDialog (
            "Operation in Progress",
            operation_launch_pending
                ? @"A $operation_label is being prepared.\n\nClosing now will cancel it."
                : @"A $operation_label is currently running.\n\nClosing now will cancel it and may leave incomplete output files."
        );

        dialog.add_response ("stay", "Keep Working");
        dialog.add_response ("quit", "Cancel & Quit");
        dialog.set_response_appearance ("quit", Adw.ResponseAppearance.DESTRUCTIVE);
        dialog.set_default_response ("stay");
        dialog.set_close_response ("stay");

        dialog.choose.begin (this, null, (obj, res) => {
            string response = dialog.choose.end (res);
            close_dialog_open = false;

            if (response == "quit") {
                force_cancel_and_close ();
            }
        });

        return true;  // Block close — dialog will handle it
    }

    /**
     * Cancel any running operation and destroy the window.
     *
     * Called when the user confirms "Cancel & Quit" from the close dialog.
     * Dispatches cancellation to the correct target (same logic as
     * on_cancel_clicked) and then closes the window.
     */
    private void force_cancel_and_close () {
        cancel_current_operation ();
        trim_tab.close_popout ();
        audio_tab.cleanup_player ();
        close_after_cancellation = true;
        maybe_finish_close_after_cancellation ();
    }

    // ═════════════════════════════════════════════════════════════════════════
    //  TOAST NOTIFICATIONS — Non-intrusive success / error overlays
    // ═════════════════════════════════════════════════════════════════════════

    /**
     * Post a success toast with an optional "Open Folder" action button.
     * Also sends a system notification so the user is informed when the app
     * is in the background or unfocused.
     */
    private void post_success_toast (string title, OperationOutputResult output_result) {
        string detail = output_result.get_display_label ();

        // ── In-app toast ─────────────────────────────────────────────────────
        var toast = new Adw.Toast (@"$title — $detail");
        toast.set_timeout (5);

        string folder_path = output_result.get_open_folder_target ();
        if (folder_path.length > 0 && FileUtils.test (folder_path, FileTest.IS_DIR)) {
            toast.set_button_label ("Open Folder");
            var binding = new MainWindowToastFolderBinding ();
            binding.folder_path = folder_path;
            toast_folder_bindings.add (binding);
            toast.button_clicked.connect (binding.on_button_clicked);
        }

        toast_overlay.add_toast (toast);

        // ── System notification (visible when the app is unfocused) ──────────
        send_system_notification (title, output_result);
    }

    /**
     * Send a desktop notification via GLib.Notification.
     *
     * Integrates with the GNOME / freedesktop notification daemon so the
     * user is informed even when the window is minimized or another app
     * has focus. The action button adapts to the result type: single-file
     * outputs get "View", while directory or multi-file outputs get
     * "Open Folder".
     */
    private void send_system_notification (string title, OperationOutputResult output_result) {
        var app = (GLib.Application) get_application ();
        if (app == null) return;

        var notification = new GLib.Notification (title);
        notification.set_body (output_result.get_notification_body ());

        if (output_result.primary_file_path.length > 0
            && !output_result.prefers_folder_action ()) {
            notification.add_button ("View", "app.view-output");
        } else if (output_result.get_open_folder_target ().length > 0) {
            notification.add_button ("Open Folder", "app.open-output-folder");
        }

        app.send_notification ("operation-complete", notification);
    }

}

// ═══════════════════════════════════════════════════════════════════════════════
//  Application entry point
//
//  activate fires on every activation — including when the user clicks the
//  dock icon while the app is already running.  We check for an existing
//  window and just present it, rather than spawning a duplicate.
// ═══════════════════════════════════════════════════════════════════════════════

#if !BULK_PLAYBACK_TEST_BUILD
int main (string[] args) {
    var app = new Adw.Application (AppIdentity.APP_ID, ApplicationFlags.DEFAULT_FLAGS);

    app.activate.connect (on_application_activate);

    return app.run (args);
}

private void start_managed_temp_cleanup_if_needed () {
    if (stale_managed_temp_cleanup_started)
        return;

    stale_managed_temp_cleanup_started = true;

    try {
        new Thread<void>.try ("managed-temp-cleanup", () => {
            ConversionUtils.cleanup_stale_managed_temp_runs ();
        });
    } catch (Error e) {
        stale_managed_temp_cleanup_started = false;
        warning ("Failed to start managed temp cleanup thread: %s", e.message);
    }
}

private void on_application_activate (GLib.Application app) {
    var gtk_app = app as Gtk.Application;
    if (gtk_app == null)
        return;

    var win = gtk_app.get_active_window () as MainWindow;
    if (win == null) {
        var adw_app = app as Adw.Application;
        if (adw_app == null)
            return;
        win = new MainWindow (adw_app);
    }
    win.present ();
    start_managed_temp_cleanup_if_needed ();
}

#endif
