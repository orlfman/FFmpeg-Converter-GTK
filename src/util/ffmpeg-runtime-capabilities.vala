using GLib;

public enum SvtAv1CrfTwoPassCapabilityStatus {
    UNKNOWN,
    PROBING,
    SUPPORTED,
    UNSUPPORTED,
    ERROR
}

public enum VmafCapabilityStatus {
    SUPPORTED,
    UNSUPPORTED,
    ERROR
}

public enum EncoderPixelFormatCapabilityStatus {
    SUPPORTED,
    UNSUPPORTED,
    ERROR
}

public class EncoderPixelFormatCapability : Object {
    public EncoderPixelFormatCapabilityStatus status {
        get; set; default = EncoderPixelFormatCapabilityStatus.ERROR;
    }
    public string? reason { get; set; default = null; }

    public EncoderPixelFormatCapability copy () {
        var duplicate = new EncoderPixelFormatCapability ();
        duplicate.status = status;
        duplicate.reason = reason;
        return duplicate;
    }
}

public class VmafCapability : Object {
    public VmafCapabilityStatus status {
        get; set; default = VmafCapabilityStatus.ERROR;
    }
    public string? reason { get; set; default = null; }

    public VmafCapability copy () {
        var duplicate = new VmafCapability ();
        duplicate.status = status;
        duplicate.reason = reason;
        return duplicate;
    }
}

public class SvtAv1CrfTwoPassCapability : Object {
    public SvtAv1CrfTwoPassCapabilityStatus status {
        get; set; default = SvtAv1CrfTwoPassCapabilityStatus.UNKNOWN;
    }
    public string? reason { get; set; default = null; }

    public SvtAv1CrfTwoPassCapability copy () {
        var duplicate = new SvtAv1CrfTwoPassCapability ();
        duplicate.status = status;
        duplicate.reason = reason;
        return duplicate;
    }
}

public class FfmpegRuntimeCapabilities : Object {
    private const uint CAPABILITY_PROBE_TIMEOUT_MS = 15000;

    private static Mutex jxl_cache_mutex;
    private static HashTable<string, bool>? jxl_encoder_cache;

    public const string JXL_ENCODER_MISSING =
        "The configured FFmpeg does not include the libjxl encoder. "
        + "Choose an FFmpeg build with libjxl or select another collage format in Preferences.";

    private HashTable<string, SvtAv1CrfTwoPassCapability> svt_crf_two_pass_cache =
        new HashTable<string, SvtAv1CrfTwoPassCapability> (str_hash, str_equal);
    private HashTable<string, VmafCapability> vmaf_cache =
        new HashTable<string, VmafCapability> (str_hash, str_equal);
    private HashTable<string, EncoderPixelFormatCapability> encoder_pixel_format_cache =
        new HashTable<string, EncoderPixelFormatCapability> (str_hash, str_equal);
    private SvtAv1CrfTwoPassCapability current_svt_crf_two_pass =
        new SvtAv1CrfTwoPassCapability ();

    public signal void svt_crf_two_pass_changed (SvtAv1CrfTwoPassCapability capability);

    public SvtAv1CrfTwoPassCapability get_current_svt_crf_two_pass () {
        return current_svt_crf_two_pass.copy ();
    }

    public void set_current_svt_crf_two_pass (SvtAv1CrfTwoPassCapabilityStatus status,
                                              string? reason = null) {
        current_svt_crf_two_pass.status = status;
        current_svt_crf_two_pass.reason = reason;
        svt_crf_two_pass_changed (current_svt_crf_two_pass.copy ());
    }

    public bool lookup_cached_svt_crf_two_pass (string binary_path,
                                                out SvtAv1CrfTwoPassCapability capability) {
        string cache_key = build_binary_cache_key (binary_path);
        SvtAv1CrfTwoPassCapability? cached = svt_crf_two_pass_cache.lookup (cache_key);
        if (cached == null) {
            capability = new SvtAv1CrfTwoPassCapability ();
            return false;
        }

        capability = cached.copy ();
        return true;
    }

    public void cache_svt_crf_two_pass (string binary_path,
                                        SvtAv1CrfTwoPassCapability capability) {
        string cache_key = build_binary_cache_key (binary_path);
        svt_crf_two_pass_cache.insert (cache_key, capability.copy ());
    }

    public static bool encoder_listing_has_libjxl (string listing) {
        foreach (unowned string line in listing.split ("\n")) {
            string[] fields = line.strip ().split_set (" \t");
            if (fields.length < 2 || fields[0].length != 6 || fields[0][0] != 'V')
                continue;

            for (int i = 1; i < fields.length; i++) {
                if (fields[i].length > 0) {
                    if (fields[i] == "libjxl")
                        return true;
                    break;
                }
            }
        }
        return false;
    }

    public static async string? get_jxl_encoder_issue (string binary_path,
                                                       Cancellable cancellable) throws IOError {
        throw_if_cancelled (cancellable);
        string cache_key = build_binary_cache_key (binary_path);
        throw_if_cancelled (cancellable);

        bool supported;
        jxl_cache_mutex.lock ();
        if (jxl_encoder_cache == null)
            jxl_encoder_cache = new HashTable<string, bool> (str_hash, str_equal);
        bool cached = jxl_encoder_cache.lookup_extended (cache_key, null, out supported);
        jxl_cache_mutex.unlock ();
        if (cached)
            return supported ? null : JXL_ENCODER_MISSING;

        try {
            string listing = yield run_subprocess_capture ({
                binary_path, "-hide_banner", "-encoders"
            }, cancellable);
            supported = encoder_listing_has_libjxl (listing);
        } catch (IOError.CANCELLED e) {
            throw e;
        } catch (Error e) {
            return "Could not check for libjxl in the configured FFmpeg (%s). "
                .printf (describe_probe_error (e.message))
                + "Check the FFmpeg path or select another collage format in Preferences.";
        }

        // Share authoritative results between Preferences and the runners.
        jxl_cache_mutex.lock ();
        jxl_encoder_cache.insert (cache_key, supported);
        jxl_cache_mutex.unlock ();
        return supported ? null : JXL_ENCODER_MISSING;
    }

    /** Run the same asynchronous probe on a private context on a worker thread. */
    public static string? check_jxl_encoder (string binary_path, Cancellable cancellable) {
        var context = new MainContext ();
        context.push_thread_default ();
        try {
            var loop = new MainLoop (context, false);
            string? issue = null;
            bool finished = false;
            get_jxl_encoder_issue.begin (binary_path, cancellable, (obj, res) => {
                try {
                    issue = get_jxl_encoder_issue.end (res);
                } catch (IOError e) {
                    // Cancellation is handled by the caller's ProcessRunner.
                }
                finished = true;
                loop.quit ();
            });
            if (!finished)
                loop.run ();
            return issue;
        } finally {
            context.pop_thread_default ();
        }
    }

    /**
     * Return the cached VMAF result for this exact FFmpeg binary, or probe it.
     * The cache key includes path, size and modification time, so replacing a
     * configured binary naturally invalidates the result.
     */
    public async VmafCapability get_vmaf_capability (
        string       binary_path,
        Cancellable cancellable
    ) throws Error {
        throw_if_cancelled (cancellable);
        string cache_key = build_binary_cache_key (binary_path);
        throw_if_cancelled (cancellable);
        VmafCapability? cached = vmaf_cache.lookup (cache_key);
        if (cached != null)
            return cached.copy ();

        VmafCapability capability = yield probe_vmaf (binary_path, cancellable);
        throw_if_cancelled (cancellable);
        // A launch failure can be transient (permissions, resource pressure,
        // etc.), so only cache authoritative filter-table results.
        if (capability.status != VmafCapabilityStatus.ERROR)
            vmaf_cache.insert (cache_key, capability.copy ());
        return capability;
    }

    /**
     * Return whether an encoder exposed by this exact FFmpeg binary accepts a
     * pixel format. The executable signature is part of the cache key, so an
     * upgraded/replaced FFmpeg is probed again automatically.
     */
    public async EncoderPixelFormatCapability get_encoder_pixel_format_capability (
        string       binary_path,
        string       encoder_name,
        string       pixel_format,
        Cancellable cancellable
    ) throws Error {
        throw_if_cancelled (cancellable);
        string cache_key = build_binary_cache_key (binary_path)
            + "|" + encoder_name + "|" + pixel_format;
        throw_if_cancelled (cancellable);
        EncoderPixelFormatCapability? cached =
            encoder_pixel_format_cache.lookup (cache_key);
        if (cached != null)
            return cached.copy ();

        EncoderPixelFormatCapability capability =
            yield probe_encoder_pixel_format (
                binary_path, encoder_name, pixel_format, cancellable);
        throw_if_cancelled (cancellable);
        // Launch failures can be transient. Only cache an authoritative
        // encoder-help result.
        if (capability.status != EncoderPixelFormatCapabilityStatus.ERROR)
            encoder_pixel_format_cache.insert (cache_key, capability.copy ());
        return capability;
    }

    /** Exact token check within FFmpeg's `Supported pixel formats:` line. */
    public static bool encoder_listing_supports_pixel_format (
        string listing,
        string pixel_format
    ) {
        const string PREFIX = "Supported pixel formats:";
        foreach (unowned string line in listing.split ("\n")) {
            string clean = line.strip ();
            int prefix_at = clean.index_of (PREFIX);
            if (prefix_at < 0)
                continue;

            string formats = clean.substring (prefix_at + PREFIX.length)
                .replace ("\t", " ");
            foreach (unowned string token in formats.split (" ")) {
                if (token == pixel_format)
                    return true;
            }
        }
        return false;
    }

    /** Ask the configured FFmpeg encoder help table about one pixel format. */
    public static async EncoderPixelFormatCapability probe_encoder_pixel_format (
        string       binary_path,
        string       encoder_name,
        string       pixel_format,
        Cancellable cancellable
    ) throws Error {
        try {
            string output = yield run_subprocess_capture ({
                binary_path, "-hide_banner", "-h", "encoder=" + encoder_name
            }, cancellable);

            var capability = new EncoderPixelFormatCapability ();
            if (encoder_listing_supports_pixel_format (output, pixel_format)) {
                capability.status = EncoderPixelFormatCapabilityStatus.SUPPORTED;
                capability.reason = "%s supports %s in this FFmpeg build."
                    .printf (encoder_name, pixel_format);
            } else {
                capability.status = EncoderPixelFormatCapabilityStatus.UNSUPPORTED;
                capability.reason = "%s does not advertise %s in this FFmpeg build."
                    .printf (encoder_name, pixel_format);
            }
            return capability;
        } catch (IOError.CANCELLED e) {
            throw e;
        } catch (Error e) {
            var capability = new EncoderPixelFormatCapability ();
            capability.status = EncoderPixelFormatCapabilityStatus.ERROR;
            capability.reason = "Could not verify whether %s supports %s (%s)."
                .printf (encoder_name, pixel_format, describe_probe_error (e.message));
            return capability;
        }
    }

    /** Exact filter-name check: `vmafmotion` must not satisfy the guard. */
    public static bool filter_listing_has_libvmaf (string listing) {
        foreach (unowned string line in listing.split ("\n")) {
            string clean = line.strip ();
            if (clean.length == 0)
                continue;

            string[] fields = clean.replace ("\t", " ").split (" ");
            foreach (unowned string field in fields) {
                if (field == "libvmaf")
                    return true;
            }
        }
        return false;
    }

    /**
     * Ask the configured FFmpeg binary whether it exposes the libvmaf filter.
     * Installing a VMAF library alone is insufficient when FFmpeg was built
     * without it, which is why the executable's filter table is authoritative.
     */
    public static async VmafCapability probe_vmaf (
        string       binary_path,
        Cancellable cancellable
    ) throws Error {
        try {
            string output = yield run_subprocess_capture ({
                binary_path, "-hide_banner", "-filters"
            }, cancellable);

            var capability = new VmafCapability ();
            if (filter_listing_has_libvmaf (output)) {
                capability.status = VmafCapabilityStatus.SUPPORTED;
                capability.reason =
                    "Quality Target: supported by this FFmpeg build (libvmaf filter found).";
            } else {
                capability.status = VmafCapabilityStatus.UNSUPPORTED;
                capability.reason =
                    "Quality Target requires an FFmpeg build with the libvmaf filter. "
                    + "Target Size remains available.";
            }
            return capability;
        } catch (IOError.CANCELLED e) {
            throw e;
        } catch (Error e) {
            var capability = new VmafCapability ();
            capability.status = VmafCapabilityStatus.ERROR;
            capability.reason =
                "Quality Target could not verify libvmaf in the configured FFmpeg "
                + "binary (%s). Target Size remains available."
                    .printf (describe_probe_error (e.message));
            return capability;
        }
    }

    public static string build_binary_cache_key (string binary_path) {
        string resolved_path = AppSettings.normalize_executable_path (binary_path, "ffmpeg");
        if (!resolved_path.contains ("/") && !Path.is_absolute (resolved_path)) {
            string? found = Environment.find_program_in_path (resolved_path);
            if (found != null) {
                resolved_path = found;
            }
        }

        var file = File.new_for_path (resolved_path);
        try {
            var info = file.query_info (
                "standard::size,time::modified,time::modified-usec",
                FileQueryInfoFlags.NONE
            );

            int64 modified_unix = 0;
            DateTime? modified_time = info.get_modification_date_time ();
            if (modified_time != null) {
                modified_unix = modified_time.to_unix ();
            }

            return resolved_path
                + "|" + ((int64) info.get_size ()).to_string ()
                + "|" + modified_unix.to_string ()
                + "|" + ((int64) info.get_attribute_uint32 ("time::modified-usec")).to_string ();
        } catch (Error e) {
            return resolved_path;
        }
    }

    public static async SvtAv1CrfTwoPassCapability probe_svt_av1_crf_two_pass (
        string binary_path,
        Cancellable cancellable) throws Error {
        throw_if_cancelled (cancellable);
        string? run_dir = null;
        string passlog_base = "";

        try {
            run_dir = ConversionUtils.create_managed_temp_run_dir (
                "runtime-capability",
                "svt-av1-crf-two-pass"
            );
            if (run_dir == null) {
                var failed = new SvtAv1CrfTwoPassCapability ();
                failed.status = SvtAv1CrfTwoPassCapabilityStatus.ERROR;
                failed.reason =
                    "SVT-AV1 CRF/QP two-pass: could not create a temporary probe directory.";
                return failed;
            }

            passlog_base = Path.build_filename (run_dir, "passlog");

            string[] base_cmd = {
                binary_path,
                "-hide_banner", "-loglevel", "error", "-nostdin",
                "-f", "lavfi", "-i", "color=c=black:s=64x64:r=2:d=1.0",
                "-frames:v", "2",
                "-an",
                "-c:v", "libsvtav1",
                "-preset", "8",
                "-crf", "40"
            };

            string[] pass1 = {};
            foreach (string arg in base_cmd) {
                pass1 += arg;
            }
            pass1 += "-pass";
            pass1 += "1";
            pass1 += "-passlogfile";
            pass1 += passlog_base;
            pass1 += "-f";
            pass1 += "null";
            pass1 += "-";
            yield run_subprocess_capture (pass1, cancellable);

            string[] pass2 = {};
            foreach (string arg in base_cmd) {
                pass2 += arg;
            }
            pass2 += "-pass";
            pass2 += "2";
            pass2 += "-passlogfile";
            pass2 += passlog_base;
            pass2 += "-f";
            pass2 += "null";
            pass2 += "-";
            yield run_subprocess_capture (pass2, cancellable);

            var supported = new SvtAv1CrfTwoPassCapability ();
            supported.status = SvtAv1CrfTwoPassCapabilityStatus.SUPPORTED;
            supported.reason = "SVT-AV1 CRF/QP two-pass: supported by this FFmpeg build.";
            return supported;
        } catch (IOError.CANCELLED e) {
            throw e;
        } catch (Error e) {
            string detail = describe_probe_error (e.message);

            var capability = new SvtAv1CrfTwoPassCapability ();
            if (e.message.index_of ("CRF does not support multi-pass") >= 0) {
                capability.status = SvtAv1CrfTwoPassCapabilityStatus.UNSUPPORTED;
                capability.reason =
                    "SVT-AV1 CRF/QP two-pass: unsupported by this FFmpeg/SVT-AV1 build.";
            } else {
                capability.status = SvtAv1CrfTwoPassCapabilityStatus.ERROR;
                capability.reason =
                    "SVT-AV1 CRF/QP two-pass: could not be verified (" + detail + ").";
            }
            return capability;
        } finally {
            cleanup_probe_artifacts (passlog_base, run_dir);
        }
    }

    private static void throw_if_cancelled (Cancellable cancellable) throws IOError {
        if (cancellable.is_cancelled ())
            throw new IOError.CANCELLED ("FFmpeg capability probe cancelled");
    }

    private static async string run_subprocess_capture (string[] cmd,
                                                        Cancellable cancellable) throws Error {
        throw_if_cancelled (cancellable);
        var launcher = new SubprocessLauncher (
            SubprocessFlags.STDOUT_PIPE | SubprocessFlags.STDERR_PIPE);
        var proc = SubprocessCompat.spawnv (launcher, cmd);

        bool timed_out = false;
        var timeout = new TimeoutSource (CAPABILITY_PROBE_TIMEOUT_MS);
        var local_cancel = new Cancellable ();
        ulong parent_id = cancellable.connect (() => { local_cancel.cancel (); });
        timeout.set_callback (() => {
            timed_out = true;
            local_cancel.cancel ();
            return Source.REMOVE;
        });
        timeout.attach (MainContext.get_thread_default ());

        string stdout_buf;
        string stderr_buf;
        try {
            yield proc.communicate_utf8_async (null, local_cancel, out stdout_buf, out stderr_buf);
            // Cancellation may land after communication completed but before
            // its continuation resumes. Do not turn that run into cached data.
            throw_if_cancelled (cancellable);
            if (!proc.get_successful ()) {
                string combined_output = build_combined_output (stderr_buf, stdout_buf);
                if (combined_output.length == 0) {
                    combined_output = proc.get_if_exited ()
                        ? "FFmpeg capability probe exited with status %d".printf (proc.get_exit_status ())
                        : "FFmpeg capability probe stopped by signal %d".printf (proc.get_term_sig ());
                }
                throw new IOError.FAILED (combined_output);
            }
            return build_combined_output (stderr_buf, stdout_buf);
        } catch (Error e) {
            // Retire the timeout before waiting so cleanup time cannot change
            // an ordinary failure into a misleading timeout diagnosis.
            timeout.destroy ();
            proc.force_exit ();
            try {
                // Cleanup must not use the cancelled token. Returning before
                // this child is reaped would let the next batch item overlap it.
                yield proc.wait_async (null);
            } catch (Error wait_error) {
                debug ("FFmpeg capability child cleanup failed: %s", wait_error.message);
            }
            if (timed_out)
                throw new IOError.TIMED_OUT ("FFmpeg capability probe timed out");
            throw_if_cancelled (cancellable);
            throw e;
        } finally {
            timeout.destroy ();
            cancellable.disconnect (parent_id);
        }
    }

    private static string describe_probe_error (string message) {
        string detail = select_probe_diagnostic_line (message) ?? message.strip ();
        if (detail.index_of ("timed out") >= 0) {
            return "the FFmpeg probe timed out";
        }
        if (detail.index_of ("Permission denied") >= 0) {
            return "permission was denied while starting ffmpeg";
        }
        if (detail.index_of ("No such file or directory") >= 0) {
            return "the configured ffmpeg binary could not be started";
        }
        return detail;
    }

    private static string build_combined_output (string? primary,
                                                 string? secondary) {
        string combined = "";
        if (primary != null && primary.strip ().length > 0) {
            combined += primary.strip ();
        }
        if (secondary != null && secondary.strip ().length > 0) {
            if (combined.length > 0) {
                combined += "\n";
            }
            combined += secondary.strip ();
        }
        return combined;
    }

    private static string? select_probe_diagnostic_line (string? text) {
        if (text == null) {
            return null;
        }

        string[] lines = text.split ("\n");

        foreach (string line in lines) {
            string clean = line.strip ();
            if (clean.index_of ("CRF does not support multi-pass") >= 0) {
                return clean;
            }
        }

        foreach (string line in lines) {
            string clean = line.strip ();
            string lower = clean.down ();
            if (clean.length == 0) {
                continue;
            }
            if (lower.contains ("[error]")
                || clean.has_prefix ("Error")
                || lower.contains ("invalid ")
                || lower.contains ("permission denied")
                || lower.contains ("no such file or directory")
                || lower.contains ("timed out")
                || lower.contains ("cannot write log file")) {
                return clean;
            }
        }

        foreach (string line in lines) {
            string clean = line.strip ();
            if (clean.length == 0) {
                continue;
            }
            if (!clean.has_prefix ("Svt[info]:")
                && !clean.has_prefix ("SvtMalloc[info]:")
                && !clean.has_prefix ("Svt[warn]:")) {
                return clean;
            }
        }

        return first_nonempty_line (text);
    }

    private static string? first_nonempty_line (string? text) {
        if (text == null) {
            return null;
        }

        foreach (string line in text.split ("\n")) {
            string clean = line.strip ();
            if (clean.length > 0) {
                return clean;
            }
        }

        return null;
    }

    private static void cleanup_probe_artifacts (string passlog_base,
                                                 string? run_dir) {
        if (passlog_base.length > 0) {
            string[] suffixes = {
                "-0.log", "-0.log.mbtree", "-0.log.cutree",
                "-0.log.temp", ".log", ".log.mbtree"
            };

            foreach (string suffix in suffixes) {
                try {
                    var file = File.new_for_path (passlog_base + suffix);
                    if (file.query_exists ()) {
                        file.delete ();
                    }
                } catch (Error e) {
                    // Best-effort cleanup for capability probes.
                }
            }
        }

        if (run_dir != null) {
            ConversionUtils.try_remove_empty_dir_chain (
                run_dir,
                ConversionUtils.get_app_temp_root ()
            );
        }
    }
}
