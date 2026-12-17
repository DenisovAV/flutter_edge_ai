package dev.llamadart.flutter_edge_ai_llama_demo;

import androidx.test.rule.ActivityTestRule;
import dev.flutter.plugins.integration_test.FlutterTestRunner;
import org.junit.Rule;
import org.junit.runner.RunWith;

// Runs an integration_test as app + androidTest APKs under `am instrument`,
// as on Google's device lab (.claude/skills/ddp-device-test).
@RunWith(FlutterTestRunner.class)
public class MainActivityTest {
    @Rule
    public ActivityTestRule<MainActivity> rule =
            new ActivityTestRule<>(MainActivity.class, true, false);
}
