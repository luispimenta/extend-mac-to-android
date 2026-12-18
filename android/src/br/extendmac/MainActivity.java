package br.extendmac;

import android.app.Activity;
import android.content.Intent;
import android.graphics.Color;
import android.graphics.Rect;
import android.media.MediaCodec;
import android.media.MediaCodecInfo;
import android.media.MediaCodecList;
import android.media.MediaFormat;
import android.os.Bundle;
import android.util.Log;
import android.view.Gravity;
import android.view.Surface;
import android.view.SurfaceHolder;
import android.view.SurfaceView;
import android.view.View;
import android.view.WindowInsets;
import android.view.WindowInsetsController;
import android.view.WindowManager;
import android.widget.FrameLayout;
import android.widget.TextView;

import java.io.DataInputStream;
import java.io.DataOutputStream;
import java.io.IOException;
import java.net.InetSocketAddress;
import java.net.Socket;
import java.nio.ByteBuffer;
import java.nio.charset.StandardCharsets;

public class MainActivity extends Activity implements SurfaceHolder.Callback {
    private static final String TAG = "ExtendMac";
    private static final int PORT = 27321;

    private TextView message;
    private volatile String token = "";
    private Session session;

    @Override protected void onCreate(Bundle b) {
        super.onCreate(b);
        getWindow().addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON);
        WindowManager.LayoutParams lp = getWindow().getAttributes();
        lp.layoutInDisplayCutoutMode = WindowManager.LayoutParams.LAYOUT_IN_DISPLAY_CUTOUT_MODE_ALWAYS;
        getWindow().setAttributes(lp);
        getWindow().setDecorFitsSystemWindows(false);

        FrameLayout root = new FrameLayout(this);
        root.setBackgroundColor(Color.BLACK);
        SurfaceView video = new SurfaceView(this);
        video.getHolder().addCallback(this);
        root.addView(video, new FrameLayout.LayoutParams(-1, -1));
        message = new TextView(this);
        message.setText("Aguardando o Mac…\nConecte o cabo USB e abra o ExtendMac no Mac.");
        message.setTextColor(Color.LTGRAY);
        message.setTextSize(20);
        message.setGravity(Gravity.CENTER);
        root.addView(message, new FrameLayout.LayoutParams(-1, -1));
        setContentView(root);

        token = getPreferences(MODE_PRIVATE).getString("token", "");
        readToken(getIntent());
    }

    @Override protected void onNewIntent(Intent i) {
        super.onNewIntent(i);
        readToken(i);
    }

    private void readToken(Intent i) {
        String t = i.getStringExtra("token");
        if (t != null && t.length() == 32) {
            token = t;
            getPreferences(MODE_PRIVATE).edit().putString("token", t).apply();
        }
    }

    @Override public void onWindowFocusChanged(boolean focus) {
        super.onWindowFocusChanged(focus);
        WindowInsetsController c = getWindow().getInsetsController();
        if (focus && c != null) {
            c.setSystemBarsBehavior(WindowInsetsController.BEHAVIOR_SHOW_TRANSIENT_BARS_BY_SWIPE);
            c.hide(WindowInsets.Type.systemBars());
        }
    }

    @Override public void surfaceCreated(SurfaceHolder h) {
        h.getSurface().setFrameRate(60, Surface.FRAME_RATE_COMPATIBILITY_FIXED_SOURCE);
        session = new Session(h.getSurface());
        session.start();
    }

    @Override public void surfaceChanged(SurfaceHolder h, int f, int w, int hh) {}

    @Override public void surfaceDestroyed(SurfaceHolder h) {
        if (session != null) session.shutdown();
        session = null;
    }

    private void showMessage(boolean on) {
        runOnUiThread(() -> message.setVisibility(on ? View.VISIBLE : View.GONE));
    }

    /** Conecta, decodifica e reconecta enquanto a tela existir. */
    private class Session extends Thread {
        private final Surface surface;
        private volatile boolean running = true;
        private volatile Socket socket;

        Session(Surface s) { super("extendmac"); surface = s; }

        void shutdown() {
            running = false;
            interrupt();
            closeSocket();
            try { join(2000); } catch (InterruptedException ignored) {}
        }

        private void closeSocket() {
            Socket s = socket;
            if (s != null) try { s.close(); } catch (IOException ignored) {}
        }

        @Override public void run() {
            while (running) {
                try { connect(); } catch (Exception e) { Log.i(TAG, "sessao encerrada: " + e); }
                closeSocket();
                if (!running) return;
                showMessage(true);
                try { Thread.sleep(700); } catch (InterruptedException e) { return; }
            }
        }

        private void connect() throws Exception {
            Socket s = new Socket();
            socket = s;
            if (!running) return;
            s.setTcpNoDelay(true);
            s.connect(new InetSocketAddress("127.0.0.1", PORT), 2000);
            DataOutputStream out = new DataOutputStream(s.getOutputStream());
            DataInputStream in = new DataInputStream(new java.io.BufferedInputStream(s.getInputStream(), 1 << 18));

            Rect r = getWindowManager().getMaximumWindowMetrics().getBounds();
            int w = Math.max(r.width(), r.height()), h = Math.min(r.width(), r.height());
            ByteBuffer hello = ByteBuffer.allocate(36);
            byte[] t = token.getBytes(StandardCharsets.US_ASCII);
            if (t.length != 32) throw new IOException("sem token; abra pelo Mac");
            hello.put(t).putShort((short) w).putShort((short) h);
            out.write(hello.array());

            // O primeiro quadro prova que o Mac aceitou; só então abre o decoder.
            int len = in.readInt(), seq = in.readInt();
            MediaCodec codec = openDecoder(w, h);
            Thread render = new Thread(() -> render(codec, out), "extendmac-render");
            try {
                codec.start();
                render.start();
                byte[] buf = new byte[1 << 20];
                while (running) {
                    if (len <= 0 || len > 32 << 20) throw new IOException("quadro invalido " + len);
                    if (buf.length < len) buf = new byte[len];
                    in.readFully(buf, 0, len);
                    int i;
                    do { i = codec.dequeueInputBuffer(100_000); } while (i < 0 && running);
                    if (i < 0) break;
                    ByteBuffer ib = codec.getInputBuffer(i);
                    ib.clear();
                    ib.put(buf, 0, len);
                    codec.queueInputBuffer(i, 0, len, seq & 0xffffffffL, 0);
                    len = in.readInt();
                    seq = in.readInt();
                }
            } finally {
                render.interrupt();
                closeSocket();
                try { render.join(1000); } catch (InterruptedException ignored) {}
                try { codec.stop(); } catch (Exception ignored) {}
                codec.release();
            }
        }

        private void render(MediaCodec codec, DataOutputStream out) {
            MediaCodec.BufferInfo info = new MediaCodec.BufferInfo();
            boolean first = true;
            try {
                while (running && !Thread.currentThread().isInterrupted()) {
                    int i = codec.dequeueOutputBuffer(info, 100_000);
                    if (i < 0) continue;
                    codec.releaseOutputBuffer(i, true);
                    out.writeInt((int) info.presentationTimeUs);
                    if (first) { first = false; showMessage(false); }
                }
            } catch (Exception e) {
                Log.i(TAG, "render parou: " + e);
                closeSocket();
            }
        }

        private MediaCodec openDecoder(int w, int h) throws IOException {
            MediaFormat f = MediaFormat.createVideoFormat(MediaFormat.MIMETYPE_VIDEO_HEVC, w, h);
            f.setInteger(MediaFormat.KEY_MAX_INPUT_SIZE, 8 << 20);
            f.setInteger(MediaFormat.KEY_PRIORITY, 0);
            f.setInteger(MediaFormat.KEY_OPERATING_RATE, 120);
            MediaCodec c = null;
            for (MediaCodecInfo ci : new MediaCodecList(MediaCodecList.ALL_CODECS).getCodecInfos()) {
                if (ci.isEncoder() || !ci.isHardwareAccelerated() || ci.getName().contains("secure")) continue;
                for (String type : ci.getSupportedTypes()) {
                    if (c == null && type.equalsIgnoreCase(MediaFormat.MIMETYPE_VIDEO_HEVC)
                            && ci.getCapabilitiesForType(type).isFeatureSupported(MediaCodecInfo.CodecCapabilities.FEATURE_LowLatency)) {
                        c = MediaCodec.createByCodecName(ci.getName());
                        f.setInteger(MediaFormat.KEY_LOW_LATENCY, 1);
                    }
                }
            }
            if (c == null) c = MediaCodec.createDecoderByType(MediaFormat.MIMETYPE_VIDEO_HEVC);
            Log.i(TAG, "decoder " + c.getName() + " " + w + "x" + h);
            try {
                c.configure(f, surface, null, 0);
            } catch (RuntimeException e) { c.release(); throw e; }
            return c;
        }
    }
}
