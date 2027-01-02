import { AbilityConstant, UIAbility, Want } from '@kit.AbilityKit';
import { window } from '@kit.ArkUI';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { NativeBridge, notifyWebForeground } from '../bridge/NativeBridge';

const TAG: string = 'ShanjiAbility';

export default class EntryAbility extends UIAbility {
  private handleWant(want: Want, emitNow: boolean): void {
    if (!want || !want.uri) {
      return;
    }
    try {
      const bridge = new NativeBridge(this.context);
      bridge.stageIncoming(want.uri, emitNow);
    } catch (err) {
      hilog.error(0x0000, TAG, 'handle incoming uri failed: %{public}s', JSON.stringify(err));
    }
  }

  onCreate(want: Want, launchParam: AbilityConstant.LaunchParam): void {
    this.handleWant(want, false);
  }

  onNewWant(want: Want, launchParam: AbilityConstant.LaunchParam): void {
    this.handleWant(want, true);
  }

  onForeground(): void {
    notifyWebForeground();
  }

  onWindowStageCreate(windowStage: window.WindowStage): void {
    windowStage.loadContent('pages/Index', (err) => {
      if (err.code) {
        hilog.error(0x0000, TAG, 'loadContent failed: %{public}s', JSON.stringify(err));
      }
    });
  }
}
