import { common } from '@kit.AbilityKit';
import { webview } from '@kit.ArkWeb';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { NativeBridge, setActiveWebController, clearActiveWebController } from '../bridge/NativeBridge';

const TAG: string = 'ShanjiIndex';

@Entry
@Component
struct Index {
  private controller: webview.WebviewController = new webview.WebviewController();
  private bridge: NativeBridge | null = null;
  @State initError: string = '';

  aboutToAppear(): void {
    try {
      const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
      this.bridge = new NativeBridge(ctx);
      this.bridge.setController(this.controller);
      webview.WebviewController.setWebDebuggingAccess(false);
    } catch (err) {
      this.initError = JSON.stringify(err);
      hilog.error(0x0000, TAG, 'init failed: %{public}s', this.initError);
    }
  }

  aboutToDisappear(): void {
    clearActiveWebController(this.controller);
  }

  build() {
    Stack() {
      if (this.bridge !== null) {
        Web({ src: 'https://appassets.local/index.html', controller: this.controller })
          .width('100%')
          .height('100%')
          .javaScriptAccess(true)
          .domStorageAccess(true)
          .fileAccess(false)
          .imageAccess(true)
          .onlineImageAccess(false)
          .mixedMode(MixedMode.All)
          .backgroundColor('#FFFFFF')
          .javaScriptProxy({
            object: this.bridge as object,
            name: 'shanjiNative',
            methodList: [
              'getEnv',
              'readText',
              'writeText',
              'stat',
              'listDir',
              'deleteFile',
              'ensureSample',
              'openExternal',
              'takeStartupPath',
              'pick',
              'getSyncToken',
              'setSyncToken',
              'httpRequest',
            ],
            controller: this.controller,
          })
          .onInterceptRequest((event) => {
            if (this.bridge === null) {
              return null;
            }
            return this.bridge.interceptUrl(event.request.getRequestUrl());
          })
          .onLoadIntercept((event) => {
            const url = event.data.getRequestUrl();
            if (url.startsWith('https://appassets.local/')) {
              return false;
            }
            if (/^(https?|mailto|tel):/i.test(url)) {
              if (this.bridge !== null) {
                this.bridge.openExternal(url);
              }
              return true;
            }
            return false;
          })
          .onPageEnd(() => {
            setActiveWebController(this.controller);
          })
          .onConsole((event) => {
            if (event) {
              hilog.info(0x0000, TAG, 'web console: %{public}s', event.message.getMessage());
            }
            return false;
          })
      } else {
        Text('闪记初始化失败：' + this.initError)
          .fontSize(16)
          .padding(24)
      }
    }
    .width('100%')
    .height('100%')
  }
}
