using System.Diagnostics;

namespace OCVideoConverter;

class Program
{
    static void Main(string[] args)
    {
        if (args.Length < 2)
        {
            PrintUsage();
            return;
        }

        // --- Parse arguments ---
        string inputPath = args[0];
        string outputPath = args[1];

        int width = 160;
        int height = 50;
        int fps = 20;
        double startTime = 0;
        double? duration = null;
        int? maxFrames = null;

        for (int i = 2; i < args.Length; i++)
        {
            switch (args[i])
            {
                case "-w":
                case "--width":
                    if (++i < args.Length && int.TryParse(args[i], out var w)) width = w;
                    break;
                case "-h":
                case "--height":
                    if (++i < args.Length && int.TryParse(args[i], out var h)) height = h;
                    break;
                case "-f":
                case "--fps":
                    if (++i < args.Length && int.TryParse(args[i], out var f)) fps = f;
                    break;
                case "--start":
                    if (++i < args.Length && double.TryParse(args[i], out var s)) startTime = s;
                    break;
                case "--duration":
                    if (++i < args.Length && double.TryParse(args[i], out var d)) duration = d;
                    break;
                case "--max-frames":
                    if (++i < args.Length && int.TryParse(args[i], out var m)) maxFrames = m;
                    break;
            }
        }

        if (!File.Exists(inputPath))
        {
            Console.Error.WriteLine($"Error: Input file not found: {inputPath}");
            return;
        }

        // --- Find ffmpeg/ffprobe ---
        string? ffmpegPath = FindExecutable("ffmpeg");
        string? ffprobePath = FindExecutable("ffprobe");
        if (ffmpegPath == null && ffprobePath == null)
        {
            Console.Error.WriteLine("Error: ffmpeg/ffprobe not found. Install FFmpeg and add to PATH.");
            return;
        }

        // --- Get video duration ---
        double videoDuration = 0;
        if (ffprobePath != null)
        {
            videoDuration = GetVideoDuration(ffprobePath, inputPath);
        }

        double effectiveDuration = duration ?? videoDuration;
        if (effectiveDuration <= 0) effectiveDuration = 10; // fallback

        int estimatedFrameCount = (int)Math.Ceiling(effectiveDuration * fps);
        Console.WriteLine($"Input:      {inputPath}");
        Console.WriteLine($"Output:     {outputPath}");
        Console.WriteLine($"Resolution: {width}x{height}");
        Console.WriteLine($"FPS:        {fps}");
        if (startTime > 0) Console.WriteLine($"Start:      {startTime}s");
        Console.WriteLine($"Duration:   {effectiveDuration:F1}s");
        Console.WriteLine($"Est. frames:{estimatedFrameCount}");
        Console.WriteLine();

        // --- Extract frames via ffmpeg ---
        byte[] frameData = ExtractFrames(ffmpegPath!, inputPath, width, height, fps, startTime, effectiveDuration, maxFrames);

        // --- Verify frame count ---
        int bytesPerFrame = width * height * 3;
        if (bytesPerFrame <= 0)
        {
            Console.Error.WriteLine("Error: Invalid frame dimensions.");
            return;
        }

        // Trim trailing partial frame if needed
        int actualFrames = frameData.Length / bytesPerFrame;
        if (actualFrames == 0)
        {
            Console.Error.WriteLine("Error: No frames extracted.");
            return;
        }

        byte[] trimmedData = frameData;
        if (frameData.Length % bytesPerFrame != 0)
        {
            trimmedData = new byte[actualFrames * bytesPerFrame];
            Array.Copy(frameData, trimmedData, trimmedData.Length);
            Console.WriteLine($"  (Trimmed {frameData.Length - trimmedData.Length} partial-bytes)");
        }

        Console.WriteLine($"Frames:     {actualFrames}");
        Console.WriteLine($"File size:  {14 + trimmedData.Length:N0} bytes");

        // --- Write OCV file ---
        using var fs = new FileStream(outputPath, FileMode.Create, FileAccess.Write);
        using var bw = new BinaryWriter(fs);
        OcvFormat.WriteHeader(bw, (ushort)width, (ushort)height, (uint)actualFrames, (ushort)fps);
        bw.Write(trimmedData);

        Console.WriteLine($"\nDone! Wrote {outputPath}");
    }

    static void PrintUsage()
    {
        Console.WriteLine("OCVideoConverter - Convert MP4 to OpenComputers Video (.ocv)");
        Console.WriteLine();
        Console.WriteLine("Usage:");
        Console.WriteLine("  OCVideoConverter <input.mp4> <output.ocv> [options]");
        Console.WriteLine();
        Console.WriteLine("Options:");
        Console.WriteLine("  -w, --width <px>       Output width  (default: 160)");
        Console.WriteLine("  -h, --height <px>      Output height (default: 50)");
        Console.WriteLine("  -f, --fps <n>          Target framerate (default: 20)");
        Console.WriteLine("  --start <seconds>      Start time offset (default: 0)");
        Console.WriteLine("  --duration <seconds>   Duration to process (default: entire video)");
        Console.WriteLine("  --max-frames <n>       Max frames to extract");
        Console.WriteLine();
        Console.WriteLine("Example:");
        Console.WriteLine("  OCVideoConverter video.mp4 out.ocv -w 80 -h 25 -f 15");
    }

    static string? FindExecutable(string name)
    {
        // Try PATH
        foreach (var dir in (Environment.GetEnvironmentVariable("PATH") ?? "").Split(Path.PathSeparator))
        {
            try
            {
                string candidate = Path.Combine(dir, name + ".exe");
                if (File.Exists(candidate)) return candidate;
            }
            catch { }
        }

        // Try common install locations
        string[] commonPaths = [
            @"C:\ffmpeg\bin",
            @"C:\Program Files\ffmpeg\bin",
            @"C:\Program Files\FFmpeg\bin",
        ];

        foreach (var dir in commonPaths)
        {
            string candidate = Path.Combine(dir, name + ".exe");
            if (File.Exists(candidate)) return candidate;
        }

        return name; // fallback: let the OS resolve it
    }

    static double GetVideoDuration(string ffprobePath, string inputPath)
    {
        try
        {
            var psi = new ProcessStartInfo(ffprobePath)
            {
                Arguments = $"-v error -select_streams v:0 -show_entries format=duration -of csv=p=0 \"{inputPath}\"",
                RedirectStandardOutput = true,
                RedirectStandardError = true,
                UseShellExecute = false,
                CreateNoWindow = true,
            };

            using var proc = Process.Start(psi);
            string output = proc!.StandardOutput.ReadToEnd().Trim();
            proc.WaitForExit();

            if (double.TryParse(output, System.Globalization.NumberStyles.Float,
                System.Globalization.CultureInfo.InvariantCulture, out var dur))
                return dur;
        }
        catch { }

        return 0;
    }

    static byte[] ExtractFrames(string ffmpegPath, string inputPath,
        int width, int height, int fps, double startTime, double duration, int? maxFrames)
    {
        string ss = startTime > 0 ? $"-ss {startTime:F3}" : "";
        string t = duration > 0 ? $"-t {duration:F3}" : "";
        string vf = $"-f rawvideo -pix_fmt rgb24 -s {width}x{height} -r {fps}";

        string arguments = $"{ss} {t} -i \"{inputPath}\" {vf} -an -sn -dn pipe:1";

        Console.WriteLine($"Running: ffmpeg {arguments}");
        Console.WriteLine();

        var psi = new ProcessStartInfo(ffmpegPath)
        {
            Arguments = arguments,
            RedirectStandardOutput = true,
            RedirectStandardError = true,
            UseShellExecute = false,
            CreateNoWindow = true,
        };

        using var proc = Process.Start(psi);

        int bytesPerFrame = width * height * 3;
        long totalRead = 0;
        int lastReportedFrame = -1;

        // Capture non-null ref for use inside closures
        var capture = proc!;

        // Read stdout in a background task
        var readTask = Task.Run(() =>
        {
            using var stdout = capture.StandardOutput.BaseStream;
            using var ms = new MemoryStream();
            byte[] buffer = new byte[65536];
            int read;

            while ((read = stdout.Read(buffer, 0, buffer.Length)) > 0)
            {
                ms.Write(buffer, 0, read);
                totalRead += read;

                int framesSoFar = (int)(totalRead / bytesPerFrame);
                if (framesSoFar > lastReportedFrame)
                {
                    lastReportedFrame = framesSoFar;
                    if (framesSoFar % 10 == 0 || framesSoFar <= 5)
                    {
                        double mb = totalRead / (1024.0 * 1024.0);
                        Console.Write($"\r  Processed {framesSoFar} frames ({mb:F1} MB)...  ");
                    }

                    if (maxFrames.HasValue && framesSoFar >= maxFrames.Value)
                    {
                        // Kill the process if we've got enough frames
                        try { capture.Kill(); } catch { }
                        break;
                    }
                }
            }

            return ms.ToArray();
        });

        // Read stderr in parallel (and discard)
        var stderrTask = Task.Run(() => capture.StandardError.ReadToEnd());

        Task.WaitAll(readTask, stderrTask);
        capture.WaitForExit();

        byte[] result = readTask.Result;
        Console.WriteLine($"\r  Processed {result.Length / bytesPerFrame} frames ({result.Length / (1024.0 * 1024.0):F1} MB)");

        return result;
    }
}
