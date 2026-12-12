package df.root;

import android.content.BroadcastReceiver;
import android.content.Context;
import android.content.Intent;
import android.content.BroadcastReceiver.PendingResult;
import android.os.PowerManager;
import android.util.Log;

import java.io.File;

public class BootReceiver extends BroadcastReceiver implements IReporter {
    private static final String TAG = "dfroot";

    @Override
    public void report(String msg) {
        Log.i(TAG, msg.trim());
    }

    @Override
    public void onReceive(Context context, Intent intent) {
        if (new File("/proc/dfroot_su").exists()) {
            Log.i(TAG, "boot: already hooked (LKM active), skipping");
            return;
        }
        Log.i(TAG, "boot: " + intent.getAction());
        final Context deCtx = context.createDeviceProtectedStorageContext();
        PowerManager pm = (PowerManager) context.getSystemService(Context.POWER_SERVICE);
        PowerManager.WakeLock wl = pm.newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "dfroot:boot");
        // goAsync()：onReceive 返回後仍保留進程優先級，否則開機階段背景執行緒會被直接殺掉。
        final PendingResult pending = goAsync();
        wl.acquire(120_000L);   // 上限 2 分鐘：部署逾時 60s，留一倍餘裕，卡死也不會長期耗電
        new Thread(() -> {
            try {
                int rc = ExploitRunner.run(deCtx, this);
                Log.i(TAG, "boot: exploit rc=" + rc);
            } catch (Exception e) {
                Log.e(TAG, "boot: exploit exception", e);
            } finally {
                try {
                    wl.release();
                } catch (Exception ignored) {
                }
                pending.finish();
            }
        }, "dfroot-boot").start();
    }
}
