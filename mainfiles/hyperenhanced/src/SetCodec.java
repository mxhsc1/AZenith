import java.lang.reflect.InvocationHandler;
import java.lang.reflect.Method;
import java.lang.reflect.Proxy;
import java.util.List;

/**
 * Forces the connected A2DP device to LHDC V5 / 96 kHz / 24-bit / 900 kbps
 * by calling BluetoothA2dp.setCodecConfigPreference() as root through app_process.
 * Pure reflection so it compiles without android.jar. Values come from what the
 * Developer options screen sends on this stack:
 *   sample rate 0x8 = 96000, codec specific 1 = 32771 (HIGH_900), priority 1000000.
 */
public class SetCodec {
    static final int SAMPLE_96K = 0x8;
    static final long QUALITY_900 = 32771L;
    static final int PRIORITY_HIGHEST = 1000000;
    static final int PROFILE_A2DP = 2;

    static void log(String s) {
        System.out.println("[SetCodec] " + s);
        System.out.flush();
    }

    public static void main(String[] args) {
        try {
            run();
        } catch (Throwable t) {
            log("FAILED: " + t);
            Throwable c = t.getCause();
            if (c != null) log("cause: " + c);
            t.printStackTrace(System.out);
            System.exit(2);
        }
    }

    static void run() throws Exception {
        // watchdog so a hung binder call never leaves a process behind
        Thread wd = new Thread() {
            public void run() {
                try { Thread.sleep(25000); } catch (InterruptedException e) { return; }
                log("timeout");
                System.exit(3);
            }
        };
        wd.setDaemon(true);
        wd.start();

        Class<?> looperC = Class.forName("android.os.Looper");
        looperC.getMethod("prepareMainLooper").invoke(null);

        Class<?> atC = Class.forName("android.app.ActivityThread");
        // A bare app_process never wires up the mainline Bluetooth service manager the way a
        // normal app does, which makes BluetoothAdapter.getDefaultAdapter() return null.
        try {
            atC.getMethod("initializeMainlineModules").invoke(null);
            log("initializeMainlineModules ok");
        } catch (Throwable t) {
            log("initializeMainlineModules skipped: " + t);
        }
        Object at = atC.getMethod("systemMain").invoke(null);
        final Object ctx = atC.getMethod("getSystemContext").invoke(at);

        Class<?> adC = Class.forName("android.bluetooth.BluetoothAdapter");
        Object adapter = null;
        try {
            adapter = adC.getMethod("getDefaultAdapter").invoke(null);
        } catch (Throwable t) {
            log("getDefaultAdapter failed: " + t);
        }
        if (adapter == null) {
            try {
                Class<?> ctxC = Class.forName("android.content.Context");
                Object mgr = ctxC.getMethod("getSystemService", String.class).invoke(ctx, "bluetooth");
                log("BluetoothManager = " + mgr);
                if (mgr != null) {
                    adapter = Class.forName("android.bluetooth.BluetoothManager")
                            .getMethod("getAdapter").invoke(mgr);
                }
            } catch (Throwable t) {
                log("BluetoothManager route failed: " + t);
            }
        }
        if (adapter == null) { log("no bluetooth adapter"); System.exit(4); }
        log("adapter = " + adapter);

        Class<?> listenerC = Class.forName("android.bluetooth.BluetoothProfile$ServiceListener");
        Object listener = Proxy.newProxyInstance(SetCodec.class.getClassLoader(),
                new Class<?>[] { listenerC }, new InvocationHandler() {
            public Object invoke(Object proxy, Method m, Object[] a) throws Throwable {
                if ("onServiceConnected".equals(m.getName())) {
                    try {
                        apply(a[1]);
                        System.exit(0);
                    } catch (Throwable t) {
                        log("apply failed: " + t);
                        Throwable c = t.getCause();
                        if (c != null) log("cause: " + c);
                        t.printStackTrace(System.out);
                        System.exit(2);
                    }
                }
                return null;
            }
        });

        Object ok = adC.getMethod("getProfileProxy", Class.forName("android.content.Context"),
                listenerC, int.class).invoke(adapter, ctx, listener, PROFILE_A2DP);
        log("getProfileProxy -> " + ok);
        looperC.getMethod("loop").invoke(null);
    }

    static void apply(Object a2dp) throws Exception {
        Class<?> A2DP = Class.forName("android.bluetooth.BluetoothA2dp");
        Class<?> STATUS = Class.forName("android.bluetooth.BluetoothCodecStatus");
        Class<?> devC = Class.forName("android.bluetooth.BluetoothDevice");
        List<?> devs = (List<?>) A2DP.getMethod("getConnectedDevices").invoke(a2dp);
        if (devs == null || devs.isEmpty()) { log("no connected A2DP device"); System.exit(4); }

        for (Object dev : devs) {
            Object status = A2DP.getMethod("getCodecStatus", devC).invoke(a2dp, dev);
            if (status == null) { log("no codec status for " + dev); continue; }
            Object cfg = STATUS.getMethod("getCodecConfig").invoke(status);
            String s = String.valueOf(cfg);
            log("current: " + s);
            if (!s.contains("LHDC V5")) { log("not on LHDC V5, skipping"); continue; }

            Class<?> cc = Class.forName("android.bluetooth.BluetoothCodecConfig");
            int type = (Integer) cc.getMethod("getCodecType").invoke(cfg);
            int sr = (Integer) cc.getMethod("getSampleRate").invoke(cfg);
            int bps = (Integer) cc.getMethod("getBitsPerSample").invoke(cfg);
            int ch = (Integer) cc.getMethod("getChannelMode").invoke(cfg);
            long s1 = (Long) cc.getMethod("getCodecSpecific1").invoke(cfg);
            long s2 = (Long) cc.getMethod("getCodecSpecific2").invoke(cfg);
            long s3 = (Long) cc.getMethod("getCodecSpecific3").invoke(cfg);
            long s4 = (Long) cc.getMethod("getCodecSpecific4").invoke(cfg);

            if (sr == SAMPLE_96K && s1 == QUALITY_900) { log("already 96 kHz / 900, nothing to do"); continue; }

            Class<?> bC = Class.forName("android.bluetooth.BluetoothCodecConfig$Builder");
            Object b = bC.getConstructor().newInstance();
            bC.getMethod("setCodecType", int.class).invoke(b, type);
            bC.getMethod("setCodecPriority", int.class).invoke(b, PRIORITY_HIGHEST);
            bC.getMethod("setSampleRate", int.class).invoke(b, SAMPLE_96K);
            bC.getMethod("setBitsPerSample", int.class).invoke(b, bps);
            bC.getMethod("setChannelMode", int.class).invoke(b, ch);
            bC.getMethod("setCodecSpecific1", long.class).invoke(b, QUALITY_900);
            bC.getMethod("setCodecSpecific2", long.class).invoke(b, s2);
            bC.getMethod("setCodecSpecific3", long.class).invoke(b, s3);
            bC.getMethod("setCodecSpecific4", long.class).invoke(b, s4);
            Object newCfg = bC.getMethod("build").invoke(b);
            log("requesting: " + newCfg);

            Class<?> cfgC = Class.forName("android.bluetooth.BluetoothCodecConfig");
            A2DP.getMethod("setCodecConfigPreference", devC, cfgC).invoke(a2dp, dev, newCfg);
            log("setCodecConfigPreference sent");
        }
    }
}
