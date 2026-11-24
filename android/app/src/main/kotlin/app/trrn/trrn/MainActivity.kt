package app.trrn.trrn

import android.content.Context
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.embedding.engine.FlutterEngineCache

/**
 * Only shows the UI. The Flutter engine (and the host server running in it)
 * belongs to [TrrnApplication], so closing this screen does not stop it.
 */
class MainActivity : FlutterActivity() {
    override fun provideFlutterEngine(context: Context): FlutterEngine? =
        FlutterEngineCache.getInstance().get(TrrnApplication.ENGINE_ID)

    override fun shouldDestroyEngineWithHost(): Boolean = false
}
