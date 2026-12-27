using System;
using System.IO;
using System.Globalization;
using System.Runtime.InteropServices;
using Microsoft.Win32.SafeHandles;
using System.Text;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Threading;
using Microsoft.Web.WebView2.Wpf;
using QuickLook.Common.Plugin;

public static class GlbSmoke {
    // Exercise a packaged plugin without registering it in the desktop QuickLook host.
    [STAThread]
    public static int Main() {
        string temp = Path.Combine(Path.GetTempPath(), "GLBLook-Smoke-" + Guid.NewGuid().ToString("N"));
        Directory.CreateDirectory(temp);
        Console.WriteLine("Test directory: " + temp);
        Environment.SetEnvironmentVariable("WEBVIEW2_USER_DATA_FOLDER", Path.Combine(temp,"profile"));
        string path = Path.Combine(temp,"sample.GLB");
        try {
            var app = new Application { ShutdownMode = ShutdownMode.OnExplicitShutdown };
            Triangle(path);
            string result = Run(path);
            app.Shutdown();
            Console.WriteLine(result);
            return result == "OK" ? 0 : 1;
        } catch (Exception error) {
            Console.Error.WriteLine(error);
            return 2;
        } finally {
            try { Directory.Delete(temp,true); } catch (IOException) { Console.WriteLine("Close WebView2 before removing the test directory."); }
        }
    }

    private const int MiB = 1024 * 1024;
    private const int MotionOffset = 128 * MiB;
    private const int MeshOffset = 256 * MiB;
    private const int BinLength = MeshOffset + 36 + 12 + 48 + 64;

    [DllImport("kernel32.dll")]
    private static extern bool DeviceIoControl(SafeFileHandle file, uint code, IntPtr input, uint inputLength,
        IntPtr output, uint outputLength, out uint returned, IntPtr overlapped);

    // All the unused clips have real channels and zero-valued translation keys
    // in the sparse part of BIN. Geometry, skin and idle keys follow their tables.
    private static byte[] SceneJson() {
        const int clips = 120, tracks = 420;
        const int times = clips * tracks, motion = times + 1;
        const int positions = motion + 1, joints = positions + 1, weights = joints + 1, bind = weights + 1;
        var json = new StringBuilder();
        void List(int count, Func<int,string> entry) {
            for (int i = 0; i < count; i++) {
                if (i > 0) json.Append(',');
                json.Append(entry(i));
            }
        }
        string View(int offset, int length) =>
            $"{{\"buffer\":0,\"byteOffset\":{offset},\"byteLength\":{length}}}";
        string Translation(int id) =>
            $"{{\"bufferView\":{id},\"componentType\":5126,\"count\":2,\"type\":\"VEC3\"}}";

        json.Append("{\"asset\":{\"version\":\"2.0\"},\"buffers\":[{\"byteLength\":").Append(BinLength)
            .Append("}],\"bufferViews\":[");
        List(times, i => View(i*24,24));
        json.Append(',').Append(View(MotionOffset,8)).Append(',').Append(View(MotionOffset+8,24))
            .Append(',').Append(View(MeshOffset,36)).Append(',').Append(View(MeshOffset+36,12))
            .Append(',').Append(View(MeshOffset+48,48)).Append(',').Append(View(MeshOffset+96,64));
        json.Append("],\"accessors\":[");
        List(times,Translation);
        json.Append(",{\"bufferView\":").Append(times).Append(",\"componentType\":5126,\"count\":2,\"type\":\"SCALAR\",\"min\":[0],\"max\":[1]},")
            .Append(Translation(motion))
            .Append(",{\"bufferView\":").Append(positions).Append(",\"componentType\":5126,\"count\":3,\"type\":\"VEC3\",\"min\":[-1,-1,0],\"max\":[1,1,0]}")
            .Append(",{\"bufferView\":").Append(joints).Append(",\"componentType\":5121,\"count\":3,\"type\":\"VEC4\"}")
            .Append(",{\"bufferView\":").Append(weights).Append(",\"componentType\":5126,\"count\":3,\"type\":\"VEC4\"}")
            .Append(",{\"bufferView\":").Append(bind).Append(",\"componentType\":5126,\"count\":1,\"type\":\"MAT4\"}]");

        json.Append(",\"animations\":[{\"name\":\"Idle_Loop\",\"samplers\":[{\"input\":").Append(times)
            .Append(",\"output\":").Append(motion)
            .Append("}],\"channels\":[{\"sampler\":0,\"target\":{\"node\":1,\"path\":\"translation\"}}]}");
        for (int c = 0; c < clips; c++) {
            json.Append(",{\"name\":\"Extra_").Append(c).Append("\",\"samplers\":[");
            List(tracks,i => $"{{\"input\":{times},\"output\":{c*tracks+i}}}");
            json.Append("],\"channels\":[");
            List(tracks,i => $"{{\"sampler\":{i},\"target\":{{\"node\":{i+2},\"path\":\"translation\"}}}}");
            json.Append("]}");
        }
        json.Append("],\"materials\":[{\"doubleSided\":true}],\"meshes\":[{\"primitives\":[{\"attributes\":{\"POSITION\":")
            .Append(positions).Append(",\"JOINTS_0\":").Append(joints).Append(",\"WEIGHTS_0\":").Append(weights)
            .Append("},\"material\":0}]}],\"skins\":[{\"joints\":[1],\"inverseBindMatrices\":").Append(bind)
            .Append("}],\"nodes\":[{\"name\":\"Triangle\",\"mesh\":0,\"skin\":0},{\"name\":\"Root\"},");
        List(tracks,i => $"{{\"name\":\"Helper_{i}\"}}");
        json.Append("],\"scenes\":[{\"nodes\":[");
        List(tracks+2,i => i.ToString(CultureInfo.InvariantCulture));
        json.Append("]}],\"scene\":0}");
        while (json.Length % 4 != 0) json.Append(' ');
        return Encoding.ASCII.GetBytes(json.ToString());
    }

    private static void Triangle(string file) {
        var json = SceneJson();
        using (var stream = File.Create(file))
        using (var writer = new BinaryWriter(stream)) {
            const uint setSparse = 0x000900C4; // FSCTL_SET_SPARSE on the test file only.
            if (!DeviceIoControl(stream.SafeFileHandle, setSparse, IntPtr.Zero, 0, IntPtr.Zero, 0, out _, IntPtr.Zero))
                Console.WriteLine("Sparse files unavailable, using a regular file.");
            writer.Write(0x46546C67);
            writer.Write(2);
            writer.Write(28 + json.Length + BinLength);
            writer.Write(json.Length);
            writer.Write(0x4E4F534A);
            writer.Write(json);
            writer.Write(BinLength);
            writer.Write(0x004E4942);
            long start = stream.Position;
            stream.Position = start + MotionOffset;
            foreach (var n in new float[]{0,1, 0,0,0, 0.35f,0.1f,0}) writer.Write(n);
            stream.Position = start + MeshOffset;
            foreach (var n in new float[]{-1,-1,0, 1,-1,0, 0,1,0}) writer.Write(n);
            writer.Write(new byte[12]);
            for (int i = 0; i < 3; i++)
                foreach (var n in new float[]{1,0,0,0}) writer.Write(n);
            for (int i = 0; i < 16; i++) writer.Write(i % 5 == 0 ? 1f : 0f);
        }
    }

    private static string Run(string file) {
        IViewer viewer = new QuickLook.Plugin.GLBLook.Plugin();
        viewer.Init();
        if (!viewer.CanHandle(file) || viewer.CanHandle("other.txt")) throw new Exception("File dispatch");
        var context = new ContextObject { IsBusy = true };
        viewer.Prepare(file,context);
        var window = new Window { Width=580, Height=600, Left=0, Top=0,
                                  ShowInTaskbar=false, ShowActivated=false };
        var frame = new DispatcherFrame();
        string result = "timeout waiting for WebView2 initialization";
        bool ready = false, loaded = false, animationRead = false;
        long fileSize = new FileInfo(file).Length;
        long motionStart = fileSize - BinLength + MotionOffset;
        long requested = 0;
        bool readTail = false;
        var timer = new DispatcherTimer { Interval=TimeSpan.FromSeconds(25) };
        timer.Tick += delegate { frame.Continue = false; };
        context.PropertyChanged += (s,e) => {
            if (e.PropertyName != "ViewerContent") return;
            window.Content = context.ViewerContent;
            Console.WriteLine("Content: " + window.Content.GetType().Name);
            var error = window.Content as TextBlock;
            if (error != null) { result="host error: "+error.Text; frame.Continue=false; }
            var control = window.Content as WebView2;
            if (control == null) return;
            control.Loaded += (sender,args) => Console.WriteLine("Loaded: " + control.IsVisible + " " + control.ActualWidth);
            control.CoreWebView2InitializationCompleted += (sender,init) => {
                if (!init.IsSuccess) { result=init.InitializationException.ToString(); frame.Continue=false; return; }
                result = "WebView2 initialized; missing ready event";
                Console.WriteLine("WebView2 runtime: " + control.CoreWebView2.Environment.BrowserVersionString);
                control.CoreWebView2.NavigationStarting += (source,args) => Console.WriteLine("Starting " + args.Uri);
                control.CoreWebView2.NavigationCompleted += (source,args) => Console.WriteLine("Navigation " + args.IsSuccess + " " + args.WebErrorStatus);
                control.CoreWebView2.ProcessFailed += (source,args) => Console.WriteLine("Process " + args.ProcessFailedKind);
                control.CoreWebView2.WebMessageReceived += (browser,message) => {
                    string text = message.TryGetWebMessageAsString();
                    if (text.StartsWith("read:", StringComparison.Ordinal)) {
                        var fields = text.Split(':');
                        if (fields.Length != 3 || !long.TryParse(fields[1], out long offset) ||
                            !int.TryParse(fields[2], out int length) || length <= 0 || length > 4 * MiB ||
                            offset < 0 || offset > fileSize - length) {
                            result = "Invalid read request";
                            frame.Continue = false;
                            return;
                        }
                        requested += length;
                        readTail |= offset + length == fileSize;
                        if (loaded && offset <= motionStart && offset + length > motionStart)
                            animationRead = true;
                        return;
                    }
                    Console.WriteLine("Viewer: " + text);
                    if (text == "ready") { ready=true; result="waiting for GLB"; return; }
                    if (ready && text == "loaded") { loaded=true; result="waiting for animation"; return; }
                    result = loaded && text == "animated" ? "OK" : "viewer: "+text;
                    frame.Continue=false;
                };
            };
        };
        try {
            window.Show();
            timer.Start();
            window.Dispatcher.BeginInvoke(new Action(() => viewer.View(file,context)));
            Dispatcher.PushFrame(frame);
            Console.WriteLine("Requested {0} of {1} bytes", requested, fileSize);
            if (result == "OK" && (!readTail || !animationRead || requested < 9 * MiB || requested >= 32 * MiB))
                return "Expected distant geometry and post-load animation reads without streaming the whole file.";
            return result;
        } finally {
            timer.Stop();
            viewer.Cleanup();
            window.Close();
        }
    }
}
