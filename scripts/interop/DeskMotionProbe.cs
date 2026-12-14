using System;
using System.Diagnostics;
using System.Globalization;
using System.IO;
using System.Runtime.InteropServices;
using System.Windows;
using System.Windows.Controls;
using System.Windows.Input;
using System.Windows.Media;
using System.Windows.Threading;

public sealed class DeskMotionProbe {
    // Windows SDK dwmapi.h uses pack(1). Read only system-wide counters.
    [StructLayout(LayoutKind.Sequential, Pack=1)]
    struct Timing {
        public uint size;
        public ulong refreshRate, period, composeRate, blank, refresh;
        public uint dxRefresh;
        public ulong compose, frame;
        public uint dxPresent;
        public ulong refreshFrame, submitted;
        public uint dxSubmitted;
        public ulong confirmed;
        public uint dxConfirmed;
        public ulong refreshConfirmed;
        public uint dxRefreshConfirmed;
        public ulong late;
        public uint outstanding;
        public ulong displayed, displayTime, refreshDisplayed, complete, completeTime;
        public ulong pending, pendingTime, framesDisplayed, framesComplete, framesPending;
        public ulong available, dropped, missed, nextDisplayed, nextPresented;
        public ulong displayCount, presentCount, started, received, drawn, empty;
    }
    [DllImport("dwmapi.dll")]
    static extern int DwmGetCompositionTimingInfo(IntPtr window, ref Timing data);
    Timing previous;
    bool valid;
    string Counters() {
        var t = new Timing { size=(uint)Marshal.SizeOf(typeof(Timing)) };
        bool ok = DwmGetCompositionTimingInfo(IntPtr.Zero, ref t) == 0;
        string row = ",,,,";
        if (ok && valid && t.refresh>=previous.refresh && t.frame>=previous.frame &&
            t.confirmed>=previous.confirmed && t.late>=previous.late)
            row = string.Format(CultureInfo.InvariantCulture,",{0},{1},{2},{3}",
                t.refresh-previous.refresh,t.frame-previous.frame,
                t.confirmed-previous.confirmed,t.late-previous.late);
        previous=t;
        valid=ok;
        return row;
    }
    [STAThread]
    static void Main() {
        new DeskMotionProbe().Run("wpf-"+Guid.NewGuid().ToString("N")+".csv",720);
    }

    readonly Stopwatch watch = new Stopwatch();
    readonly TranslateTransform move = new TranslateTransform();
    readonly TextBlock label = new TextBlock();
    long epoch, start, last = -1, first, end, sum, worst;
    int frames, total, skipped, gaps, count, limit;
    StreamWriter log;

    void Flush(long until) {
        log.WriteLine(string.Format(CultureInfo.InvariantCulture,
            "{0},{1},{2},{3},{4:F3},{5},{6},{7},{8:F3},{9:F3},{10}",
            epoch+start,start,until-start,frames,1000.0*frames/(until-start),skipped,
            first,end,count==0?0:sum/10000.0/count,worst/10000.0,gaps)+Counters());
        log.Flush();
        start = until;
        frames = skipped = gaps = count = 0;
        sum = worst = first = end = 0;
    }
    void Advance(long ms) {
        while (start+5000 <= ms) Flush(start+5000);
    }
    void Render(object sender, EventArgs e) {
        long ms = watch.ElapsedMilliseconds;
        if (ms >= limit) return;
        Advance(ms);
        long t = ((RenderingEventArgs)e).RenderingTime.Ticks;
        if (t <= last) { skipped++; return; }
        if (last >= 0) {
            long dt = t-last;
            sum += dt;
            count++;
            worst = Math.Max(worst,dt);
            if (dt > 250000) gaps++;
        }
        if (frames++ == 0) first = t;
        last = end = t;
        total++;
        move.X = ms*0.42 % 480;
        move.Y = ms*0.12 % 288;
        label.Text = string.Format(CultureInfo.InvariantCulture,
            "  WPF  {0:0000}.{1:000} s   FRAME {2:000000}   ESC  ",ms/1000,ms%1000,total);
    }
    public void Run(string path, int seconds) {
        limit = seconds*1000;
        var w = new Window { Title="Desk Remote - WPF motion test - Esc to close",
            WindowState=WindowState.Maximized, Topmost=false };
        var tile = new DrawingGroup();
        var font = new Typeface("Consolas");
        using (var dc = tile.Open()) {
            for (int i=0; i<12; i++) {
                int x=i%3*160, y=i/3*72;
                dc.DrawRectangle(i%2==0?Brushes.MidnightBlue:Brushes.DarkSlateBlue,
                    null,new Rect(x,y,160,72));
                dc.DrawRectangle(Brushes.CadetBlue,null,new Rect(x,y,i*11+16,4));
                dc.DrawText(new FormattedText("DESK "+(100+i),CultureInfo.InvariantCulture,
                    FlowDirection.LeftToRight,font,25,Brushes.White,1.0),new Point(x+18,y+20));
            }
        }
        tile.Freeze();
        var grid = new Grid { Background=new DrawingBrush(tile) {
            TileMode=TileMode.Tile, ViewportUnits=BrushMappingMode.Absolute,
            Viewport=new Rect(0,0,480,288), Transform=move } };
        label.FontFamily=font.FontFamily;
        label.FontSize=36;
        label.Background=Brushes.Black;
        label.Foreground=Brushes.Gold;
        label.HorizontalAlignment=HorizontalAlignment.Center;
        label.VerticalAlignment=VerticalAlignment.Center;
        grid.Children.Add(label);
        w.Content=grid;
        w.PreviewKeyDown += delegate(object s, KeyEventArgs e) { if(e.Key==Key.Escape) w.Close(); };
        var timer = new DispatcherTimer(DispatcherPriority.Normal);
        timer.Interval=TimeSpan.FromMilliseconds(100);
        timer.Tick += delegate {
            long ms = watch.ElapsedMilliseconds;
            Advance(Math.Min(limit,ms));
            if(ms>=limit) w.Close();
        };
        using (log = new StreamWriter(new FileStream(path,FileMode.CreateNew,FileAccess.Write,FileShare.Read))) {
            log.WriteLine("utc_start_ms,start_ms,window_ms,unique_frames,fps,nonincreasing,first_wpf_ticks,last_wpf_ticks,mean_interval_ms,max_interval_ms,gaps_over_25ms,dwm_refresh,dwm_frame,dwm_confirmed,dwm_late");
            log.Flush();
            w.Loaded += delegate {
                Counters();
                epoch=(DateTime.UtcNow.Ticks-621355968000000000L)/10000;
                watch.Start();
                CompositionTarget.Rendering += Render;
                timer.Start();
            };
            try { w.ShowDialog(); }
            finally {
                timer.Stop();
                CompositionTarget.Rendering -= Render;
                long ms=Math.Min(limit,watch.ElapsedMilliseconds);
                Advance(ms);
                if (ms>start) Flush(ms);
            }
        }
    }
}
