using System;
using System.Globalization;
using System.IO;
using System.Threading;
using System.Threading.Tasks;
using System.Web;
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
    private const int MaxSize = 256 * 1024 * 1024;

    private readonly string _path;
    private readonly ContextObject _context;
    private readonly Dispatcher _dispatcher = Dispatcher.CurrentDispatcher;
    private readonly CancellationTokenSource _stop = new CancellationTokenSource();
    private readonly DispatcherTimer _timeout = new DispatcherTimer { Interval = TimeSpan.FromSeconds(60) };
    private WebView2 _browser;
    private bool _sending;
    private bool _disposed;

    internal PreviewSession(string path, ContextObject context)
    {
        _path = path;
        _context = context;
        _timeout.Tick += (_, __) => Fail("模型加载超时，请重新打开预览。");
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
        web.NavigationStarting += (_, e) => e.Cancel = e.Uri != Page || _sending;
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
            if (!e.IsSuccess && !_sending) Fail("本地预览页面加载失败。");
        };
        web.ProcessFailed += (_, e) =>
        {
            if (e.ProcessFailedKind == CoreWebView2ProcessFailedKind.BrowserProcessExited ||
                e.ProcessFailedKind == CoreWebView2ProcessFailedKind.RenderProcessExited)
                Fail("预览进程已退出，请重新打开模型。");
        };
    }

    private async void MessageReceived(object sender, CoreWebView2WebMessageReceivedEventArgs e)
    {
        if (_disposed || e.Source != Page) return;
        try
        {
            switch (e.WebMessageAsJson)
            {
                case "\"ready\"" when !_sending:
                    _sending = true;
                    // QuickLook hides busy content. Show the page before it requests its first frame.
                    _context.IsBusy = false;
                    var token = _stop.Token;
                    await Task.Run(() => SendFile(token), token);
                    break;
                case "\"loaded\"":
                case "\"error\"":
                    // The viewer displays detailed parse and renderer errors itself.
                    _timeout.Stop();
                    _context.IsBusy = false;
                    break;
            }
        }
        catch (OperationCanceledException) when (_disposed) { }
        catch (InvalidDataException ex) { Fail(ex.Message); }
        catch (Exception) { Fail("无法读取模型，请检查文件是否完整且可访问。"); }
    }

    private void SendFile(CancellationToken token)
    {
        using var input = new FileStream(_path, FileMode.Open, FileAccess.Read,
            FileShare.Read | FileShare.Delete, 65536, FileOptions.SequentialScan);
        long size = input.Length;
        if (size > MaxSize) throw new InvalidDataException("快速预览支持最大 256 MiB 的 GLB。");
        using var reader = new BinaryReader(input);
        if (size < 20 || reader.ReadUInt32() != 0x46546C67 || reader.ReadUInt32() != 2 ||
            reader.ReadUInt32() != size || reader.ReadUInt32() > size - 20 || reader.ReadUInt32() != 0x4E4F534A)
            throw new InvalidDataException("请选择完整的 GLB 2.0 文件。");

        input.Position = 0;
        string name = HttpUtility.JavaScriptStringEncode(Path.GetFileName(_path), true);
        Post("{\"type\":\"begin\",\"name\":" + name + ",\"size\":" +
            size.ToString(CultureInfo.InvariantCulture) + "}", token);

        // Keep at most one encoded chunk waiting on the UI dispatcher.
        var bytes = new byte[384 * 1024];
        while (input.Position < size)
        {
            token.ThrowIfCancellationRequested();
            int count = input.Read(bytes, 0, (int)Math.Min(bytes.Length, size - input.Position));
            if (count == 0) throw new EndOfStreamException();
            Post("{\"type\":\"chunk\",\"data\":\"" + Convert.ToBase64String(bytes, 0, count) + "\"}", token);
        }
        Post("{\"type\":\"end\"}", token);
    }

    private void Post(string json, CancellationToken token)
    {
        _dispatcher.Invoke(() =>
        {
            token.ThrowIfCancellationRequested();
            var web = _browser.CoreWebView2;
            if (web.Source != Page) throw new InvalidOperationException();
            web.PostWebMessageAsJson(json);
        }, DispatcherPriority.Background, token);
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
        _timeout.Stop();
        _stop.Cancel();
        _stop.Dispose();
        _browser?.Dispose();
        _browser = null;
    }
}
