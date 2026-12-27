using System;
using System.Globalization;
using System.IO;
using System.Threading;
using System.Threading.Tasks;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Threading;
using Microsoft.Web.WebView2.Core;
using Microsoft.Web.WebView2.Wpf;
using QuickLook.Common.Plugin;

namespace QuickLook.Plugin.GLBLook;

public sealed class Plugin : IViewer
{
    private PreviewSession _session;

    public int Priority => 10;

    public void Init() { }

    public bool CanHandle(string path) =>
        string.Equals(Path.GetExtension(path), ".glb", StringComparison.OrdinalIgnoreCase)
        && !Directory.Exists(path);

    public void Prepare(string path, ContextObject context)
    {
        context.PreferredSize = new Size(800, 780);
        context.FullWindowDragging = false;
    }

    public void View(string path, ContextObject context)
    {
        Cleanup();
        context.Title = Path.GetFileName(path);
        _session = new PreviewSession(path, context);
        _session.Start();
    }

    public void Cleanup()
    {
        _session?.Dispose();
        _session = null;
    }
}

// All WebView2 calls and QuickLook UI updates run on the WPF dispatcher.
// Each preview owns its cancellation state, even when QuickLook reuses the window.
internal sealed class PreviewSession : IDisposable
{
    private const string Host = "glblook.invalid";
    private const string Page = "https://" + Host + "/index.html";
    private const int MaxRange = 4 * 1024 * 1024;

    private readonly string _path;
    private readonly ContextObject _context;
    private readonly Dispatcher _dispatcher = Dispatcher.CurrentDispatcher;
    private readonly CancellationTokenSource _stop = new CancellationTokenSource();
    private readonly DispatcherTimer _timeout = new DispatcherTimer { Interval = TimeSpan.FromSeconds(60) };
    private WebView2 _browser;
    private FileSource _source;
    private bool _started;
    private bool _loaded;
    private bool _reading;
    private bool _finished;
    private bool _disposed;

    internal PreviewSession(string path, ContextObject context)
    {
        _path = path;
        _context = context;
        _timeout.Tick += (_, __) => ReadFailure("模型加载超时，请重新打开预览。");
    }

    internal async void Start()
    {
        try
        {
            string folder = Path.Combine(Path.GetDirectoryName(typeof(Plugin).Assembly.Location), "viewer");
            if (!File.Exists(Path.Combine(folder, "index.html")))
            {
                Fail("缺少本地预览页面，请重新安装 GLBLook。");
                return;
            }

            _timeout.Start();
            _browser = new WebView2
            {
                CreationProperties = new CoreWebView2CreationProperties
                {
                    UserDataFolder = Path.Combine(Environment.GetFolderPath(
                        Environment.SpecialFolder.LocalApplicationData), "GLBLook", "WebView2")
                },
                AllowExternalDrop = false
            };
            _context.ViewerContent = _browser;
            await _browser.EnsureCoreWebView2Async();
            if (_disposed) return;

            var web = _browser.CoreWebView2;
            Configure(web, folder);
            web.WebMessageReceived += MessageReceived;
            web.Navigate(Page);
        }
        catch (WebView2RuntimeNotFoundException)
        {
            Fail("未检测到 Microsoft Edge WebView2 运行时，请安装后重启 QuickLook。");
        }
        catch (Exception)
        {
            Fail("无法启动预览页面，请检查 GLBLook 安装和 WebView2 运行时版本。");
        }
    }

    private void Configure(CoreWebView2 web, string folder)
    {
        var settings = web.Settings;
        settings.AreHostObjectsAllowed = false;
        settings.AreDevToolsEnabled = false;
        settings.AreBrowserAcceleratorKeysEnabled = false;
        settings.AreDefaultContextMenusEnabled = false;
        settings.AreDefaultScriptDialogsEnabled = false;
        settings.IsStatusBarEnabled = false;
        settings.IsPinchZoomEnabled = false;
        settings.IsZoomControlEnabled = false;
        settings.IsWebMessageEnabled = true;

        // Only the bundled viewer is mapped. The model's directory is never exposed.
        web.SetVirtualHostNameToFolderMapping(Host, folder, CoreWebView2HostResourceAccessKind.Deny);
        web.NavigationStarting += (_, e) => e.Cancel = e.Uri != Page || _started;
        web.FrameNavigationStarting += (_, e) => e.Cancel = true;
        web.NewWindowRequested += (_, e) => e.Handled = true;
        web.LaunchingExternalUriScheme += (_, e) => e.Cancel = true;
        web.PermissionRequested += (_, e) => e.State = CoreWebView2PermissionState.Deny;
        web.DownloadStarting += (_, e) => e.Cancel = true;
        web.AddWebResourceRequestedFilter("*", CoreWebView2WebResourceContext.All,
            CoreWebView2WebResourceRequestSourceKinds.Document);
        web.WebResourceRequested += (_, e) =>
        {
            string uri = e.Request.Uri;
            if (uri == Page || uri.StartsWith("blob:https://" + Host + "/", StringComparison.Ordinal)) return;
            e.Response = web.Environment.CreateWebResourceResponse(null, 403, "Forbidden", "");
        };
        web.NavigationCompleted += (_, e) =>
        {
            if (!e.IsSuccess && !_started) Fail("本地预览页面加载失败。");
        };
        web.ProcessFailed += (_, e) =>
        {
            if (e.ProcessFailedKind == CoreWebView2ProcessFailedKind.BrowserProcessExited ||
                e.ProcessFailedKind == CoreWebView2ProcessFailedKind.RenderProcessExited)
                Fail("预览进程已退出，请重新打开模型。");
        };
    }

    private void MessageReceived(object sender, CoreWebView2WebMessageReceivedEventArgs e)
    {
        if (_finished || e.Source != Page) return;
        try
        {
            // Start the async work with the WPF synchronization context, outside WebView2's callback.
            var message = e.TryGetWebMessageAsString();
            _dispatcher.InvokeAsync(() => Serve(message));
        }
        catch (ArgumentException) { ReadFailure("预览页面的文件请求无效。"); }
    }

    private async void Serve(string message)
    {
        if (_finished) return;
        try
        {
            var web = _browser.CoreWebView2;
            if (web.Source != Page) throw new InvalidDataException("预览页面已更改。");
            var token = _stop.Token;
            if (message == "ready" && !_started)
            {
                _started = true;
                _context.IsBusy = false;
                var source = await Task.Run(() => new FileSource(_path), token);
                if (_finished) { source.Dispose(); return; }
                _source = source;
                if (web.Source != Page) throw new InvalidDataException("预览页面已更改。");
                web.PostWebMessageAsJson("{\"type\":\"source\",\"size\":" +
                    source.Length.ToString(CultureInfo.InvariantCulture) + "}");
                return;
            }

            if (message == "error" || message == "finished")
            {
                FinishReading();
                _context.IsBusy = false;
                return;
            }

            // The static frame is ready. The viewer may still need this exact file
            // for other clips, even after a long pause or a failed clip selection.
            if (message == "loaded" && _source != null)
            {
                _loaded = true;
                if (!_reading) _timeout.Stop();
                _context.IsBusy = false;
                return;
            }
            if (_loaded && (message == "animated" || message == "animation-error"))
                return;

            var file = _source;
            if (file == null || _reading || message.Length > 32)
                throw new InvalidDataException("预览文件读取顺序无效。");
            var parts = message.Split(':');
            if (parts.Length != 3 || parts[0] != "read" ||
                !uint.TryParse(parts[1], NumberStyles.None, CultureInfo.InvariantCulture, out uint offset) ||
                !int.TryParse(parts[2], NumberStyles.None, CultureInfo.InvariantCulture, out int count) ||
                count <= 0 || count > MaxRange || offset > file.Length - count)
                throw new InvalidDataException("预览页面请求的文件范围无效。");

            _reading = true;
            if (_loaded) _timeout.Start();
            var data = await Task.Run(() => file.ReadAsync(offset, count, token), token);
            if (_finished) return;
            if (web.Source != Page) throw new InvalidDataException("预览页面已更改。");

            // Each message has its own read-only mapping. The JS view stays valid until
            // releaseBuffer(), even when the host closes its handle after posting.
            using var shared = web.Environment.CreateSharedBuffer((ulong)count);
            using (var output = shared.OpenStream()) output.Write(data, 0, count);
            web.PostSharedBufferToScript(shared, CoreWebView2SharedBufferAccess.ReadOnly, null);
            _reading = false;
            // After the first frame only an outstanding read should time out.
            _timeout.Stop();
            if (!_loaded) _timeout.Start();
        }
        catch (Exception) when (_finished) { }
        catch (InvalidDataException ex) { ReadFailure(ex.Message); }
        catch (NotImplementedException) { ReadFailure("请更新 Microsoft Edge WebView2 运行时后再预览。"); }
        catch (Exception) { ReadFailure("无法读取模型，请检查文件是否完整且可访问。"); }
    }

    // Open one file for the lifetime of the request. Never resolve a path supplied by JS.
    private sealed class FileSource : IDisposable
    {
        private readonly FileStream _input;
        private byte[] _scratch = Array.Empty<byte>();
        internal long Length { get; }

        internal FileSource(string path)
        {
            _input = new FileStream(path, FileMode.Open, FileAccess.Read, FileShare.Read | FileShare.Delete,
                4096, FileOptions.Asynchronous | FileOptions.RandomAccess);
            try
            {
                Length = _input.Length;
                using var reader = new BinaryReader(_input, System.Text.Encoding.UTF8, leaveOpen: true);
                if (Length < 28 || Length > uint.MaxValue || reader.ReadUInt32() != 0x46546C67 ||
                    reader.ReadUInt32() != 2 || reader.ReadUInt32() != Length ||
                    reader.ReadUInt32() > Length - 20 || reader.ReadUInt32() != 0x4E4F534A)
                    throw new InvalidDataException("请选择完整的 GLB 2.0 文件。");
            }
            catch
            {
                _input.Dispose();
                throw;
            }
        }

        // The page serializes reads, allowing the worker to reuse a single bounded buffer.
        internal async Task<byte[]> ReadAsync(long offset, int count, CancellationToken token)
        {
            token.ThrowIfCancellationRequested();
            _input.Position = offset;
            if (_scratch.Length < count) _scratch = new byte[count];
            int done = 0;
            while (done < count)
            {
                int n = await _input.ReadAsync(_scratch, done, count - done, token).ConfigureAwait(false);
                if (n == 0) throw new EndOfStreamException();
                done += n;
            }
            return _scratch;
        }

        public void Dispose() => _input.Dispose();
    }

    private void FinishReading()
    {
        if (_finished) return;
        _finished = true;
        _timeout.Stop();
        _stop.Cancel();
        _source?.Dispose();
        _source = null;
    }

    private void ReadFailure(string message)
    {
        if (_finished) return;
        if (!_loaded) { Fail(message); return; }

        // Let the page retain its static scene and reject the pending animation read.
        FinishReading();
        try
        {
            var web = _browser?.CoreWebView2;
            if (web?.Source == Page) web.PostWebMessageAsJson("{\"type\":\"read-error\"}");
        }
        catch (Exception ex) when (ex is InvalidOperationException || ex is System.Runtime.InteropServices.COMException)
        {
            // The WebView has already closed or its process has exited.
        }
    }

    private void Fail(string message)
    {
        // Closing a WebView from inside a WebView2 callback can re-enter the controller.
        _dispatcher.InvokeAsync(() =>
        {
            if (_disposed) return;
            if (_browser == null || ReferenceEquals(_context.ViewerContent, _browser))
            {
                _context.ViewerContent = new TextBlock
                {
                    Text = message, TextWrapping = TextWrapping.Wrap, Margin = new Thickness(24),
                    HorizontalAlignment = HorizontalAlignment.Center, VerticalAlignment = VerticalAlignment.Center
                };
                _context.IsBusy = false;
            }
            Dispose();
        });
    }

    public void Dispose()
    {
        if (_disposed) return;
        _disposed = true;
        FinishReading();
        _stop.Dispose();
        _browser?.Dispose();
        _browser = null;
    }
}
