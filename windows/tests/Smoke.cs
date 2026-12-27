using System;
using System.IO;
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

    private static void Triangle(string file) {
        const string json = @"{""asset"":{""version"":""2.0""},""buffers"":[{""byteLength"":36}],""bufferViews"":[{""buffer"":0,""byteLength"":36}],""accessors"":[{""bufferView"":0,""componentType"":5126,""type"":""VEC3"",""count"":3,""min"":[-1,-1,0],""max"":[1,1,0]}],""materials"":[{""doubleSided"":true}],""meshes"":[{""primitives"":[{""attributes"":{""POSITION"":0},""material"":0}]}],""nodes"":[{""mesh"":0}],""scenes"":[{""nodes"":[0]}],""scene"":0}";
        var text = Encoding.ASCII.GetBytes(json.PadRight((json.Length + 3) & ~3));
        using (var writer = new BinaryWriter(File.Create(file))) {
            writer.Write(0x46546C67);
            writer.Write(2);
            writer.Write(28 + text.Length + 36);
            writer.Write(text.Length);
            writer.Write(0x4E4F534A);
            writer.Write(text);
            writer.Write(36);
            writer.Write(0x004E4942);
            foreach (var n in new float[]{-1,-1,0,1,-1,0,0,1,0}) writer.Write(n);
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
        bool ready = false;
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
                    Console.WriteLine("Viewer: " + text);
                    if (text == "ready") { ready=true; result="waiting for GLB"; return; }
                    result = ready && text == "loaded" ? "OK" : "viewer: "+text;
                    frame.Continue=false;
                };
            };
        };
        try {
            window.Show();
            timer.Start();
            window.Dispatcher.BeginInvoke(new Action(() => viewer.View(file,context)));
            Dispatcher.PushFrame(frame);
            return result;
        } finally {
            timer.Stop();
            viewer.Cleanup();
            window.Close();
        }
    }
}
