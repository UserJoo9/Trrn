import Flutter
import UIKit

class SceneDelegate: FlutterSceneDelegate {
  /// Shows the app's single Flutter engine (started at launch in AppDelegate)
  /// instead of creating a new one from the storyboard.
  override func scene(_ scene: UIScene, willConnectTo session: UISceneSession, options connectionOptions: UIScene.ConnectionOptions) {
    guard let windowScene = scene as? UIWindowScene,
          let app = UIApplication.shared.delegate as? AppDelegate else { return }
    let window = UIWindow(windowScene: windowScene)
    let controller = FlutterViewController(engine: app.flutterEngine, nibName: nil, bundle: nil)
    window.rootViewController = controller
    self.window = window
    window.makeKeyAndVisible()
    // Lets Flutter hook the scene's life cycle to the engine.
    super.scene(scene, willConnectTo: session, options: connectionOptions)
  }
}
