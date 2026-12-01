import android.content.ComponentName;
import android.content.Intent;
import android.os.PersistableBundle;
import java.io.BufferedReader;
import java.io.FileInputStream;
import java.io.InputStreamReader;
import java.lang.reflect.Method;
import java.nio.charset.StandardCharsets;
import java.util.Iterator;
import org.json.JSONObject;

public class AtlasProvisionProbe {
    public static void main(String[] args) throws Exception {
        if (args.length != 1) throw new IllegalArgumentException("Expected a provisioning file");
        String line;
        try (BufferedReader reader = new BufferedReader(new InputStreamReader(
                new FileInputStream(args[0]), StandardCharsets.UTF_8))) {
            line = reader.readLine();
        }
        if (line == null || line.length() > 16384) throw new IllegalArgumentException("Invalid provisioning file");
        JSONObject extras = new JSONObject(line).getJSONObject("android.app.extra.PROVISIONING_ADMIN_EXTRAS_BUNDLE");
        PersistableBundle bundle = new PersistableBundle();
        Iterator<String> keys = extras.keys();
        while (keys.hasNext()) {
            String key = keys.next();
            bundle.putString(key, extras.getString(key));
        }
        Intent intent = new Intent("android.app.action.ADMIN_POLICY_COMPLIANCE");
        intent.setComponent(new ComponentName("com.taksolutions.atlasmdm", "com.taksolutions.atlasmdm.admin.PolicyComplianceActivity"));
        intent.putExtra("android.app.extra.PROVISIONING_ADMIN_EXTRAS_BUNDLE", bundle);
        intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK);
        Object service = Class.forName("android.app.ActivityManager").getMethod("getService").invoke(null);
        for (Method method : Class.forName("android.app.IActivityManager").getMethods()) {
            if (method.getName().equals("startActivityAsUserWithFeature")) {
                int result = (Integer) method.invoke(service, null, "com.android.shell", null, intent,
                        null, null, null, 0, 0, null, null, 0);
                if (result != 0) throw new IllegalStateException("Provisioning activity failed: " + result);
                System.out.println("ATLAS provisioning activity started");
                System.exit(0);
            }
        }
        throw new IllegalStateException("Android activity start API unavailable");
    }
}