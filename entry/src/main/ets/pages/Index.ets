import native from 'liblightcraft.so';
import { common } from '@kit.AbilityKit';
import { fileIo, fileUri, picker } from '@kit.CoreFileKit';
import { i18n } from '@kit.LocalizationKit';
import { BusinessError, deviceInfo } from '@kit.BasicServicesKit';
import { display, KeyboardAvoidMode } from '@kit.ArkUI';
// 命名导入（总纲 §12.4）：写成默认导入会连锁报 arkts-no-any-unknown 等假错。
import { inputMethod } from '@kit.IMEKit';
import { readSystemTheme } from '../SystemTheme';

// Matches the Config::from_json contract in the Rust worker (native/rust/src/lib.rs).
class NativeConfig {
  files: string = '';
  documents: string = '';
  scale: number = 1;
  language: string = '';
  systemTheme: string = '';
  deviceType: string = '';
  widthVp: number = 0;
  constructor(files: string, documents: string, scale: number, language: string,
              systemTheme: string, deviceType: string, widthVp: number) {
    this.files = files;
    this.documents = documents;
    this.scale = scale;
    this.language = language;
    this.systemTheme = systemTheme;
    this.deviceType = deviceType;
    this.widthVp = widthVp;
  }
}

class NativeMessage {
  kind: string = '';
  text: string = '';
}

class NativeInput {
  kind: string = '';
  code: number = 0;
  action: number = 0;
}

function basename(name: string): string {
  if (name.length === 0) {
    return '';
  }
  let idx = name.lastIndexOf('/');
  if (idx < 0) {
    idx = name.lastIndexOf('\\');
  }
  return idx >= 0 ? name.substring(idx + 1) : name;
}

@Entry
@Component
struct Index {
  @State private failure: string = '';
  @State private initialized: boolean = false;
  @State private startupVisible: boolean = true;
  @State private startupOpacity: number = 1;
  @State private startupScale: number = 1;
  private startupFading: boolean = false;
  private context: common.UIAbilityContext = this.getUIContext().getHostContext() as common.UIAbilityContext;
  private generation: number = 0;
  // A recreated page must not let a stale async result drive the current page.
  private alive: boolean = false;
  // The URI a save-picker granted us, kept so an ordinary write can reuse it.
  private exportUri: string = '';
  // 中文输入法（总纲 §12 官方「自定义编辑框」方案，DeckCraft/WordCraft/GridCraft/CadCraft
  // 同一修法，真机 46G0225429001073 实证可输入中文）：attach 前必须先有一个获焦的
  // ArkUI 编辑组件（XComponent 原生表面不算），且监听器必须在 attach 成功之后注册
  // （提前注册抛 12800009，键盘完全不弹）。C++ NAPI 的 OH_InputMethodController_Attach
  // 路径在本机只会弹纯英文键盘（无中文切换），已移除，改走本方案。
  private imeController: inputMethod.InputMethodController | undefined = undefined;
  private imeAttached: boolean = false;
  private imeBound: boolean = false;
  private imeInComposition: boolean = false;
  private imeShown: boolean = false;

  aboutToAppear(): void {
    console.info('LightCraft native page appearing');
    this.alive = true;
    this.generation++;
    this.startupVisible = true;
    this.startupOpacity = 1;
    this.startupScale = 1;
    this.startupFading = false;
    this.getUIContext().setKeyboardAvoidMode(KeyboardAvoidMode.RESIZE);
    this.initializeHost(this.generation);
  }

  private async initializeHost(generation: number): Promise<void> {
    try {
      // Presets and export defaults live in the app sandbox (the engine creates subdirs on demand).
      let documents = this.context.filesDir + '/Documents';
      if (!this.alive || generation !== this.generation) {
        return;
      }
      let scale: number = this.getUIContext().vp2px(1);
      let widthVp: number = this.getUIContext().px2vp(display.getDefaultDisplaySync().width);
      let language = i18n.System.getSystemLanguage();
      let systemTheme = readSystemTheme();
      let config = new NativeConfig(this.context.filesDir, documents, scale, language, systemTheme,
        deviceInfo.deviceType, widthVp);
      native.init(JSON.stringify(config), (id: number, message: string, data: ArrayBuffer): void => {
        this.receive(id, message, data);
      });
      this.initialized = true;
      this.failure = '';
    } catch (error) {
      if (this.alive && generation === this.generation) {
        this.failure = (error as Error).message;
      }
    }
  }

  aboutToDisappear(): void {
    this.alive = false;
    this.generation++;
    this.initialized = false;
    try {
      native.active(false);
    } catch (error) {
      console.info('LightCraft active(false) unavailable');
    }
    // 页面销毁时解绑输入法，防止 IME 客户端泄漏（总纲 §12：attach/detach 必须配对）。
    if (this.imeAttached && this.imeController) {
      this.imeController.hideTextInput().catch(() => {
      });
      this.imeController.detach().catch(() => {
      });
      this.imeAttached = false;
      this.imeShown = false;
    }
  }

  onBackPress(): boolean {
    // Map the system back gesture to an Escape key-down/up for the editor. 2070 is the real
    // KEY_ESCAPE (the old 2051 was KEY_SYM and only "worked" against a mis-mapped key table).
    let input = new NativeInput();
    input.kind = 'key';
    input.code = 2070;
    input.action = 0;
    native.input(JSON.stringify(input));
    input.action = 1;
    native.input(JSON.stringify(input));
    return true;
  }

  private receive(id: number, message: string, data: ArrayBuffer): void {
    let request = JSON.parse(message) as NativeMessage;
    if (request.kind !== 'ready') {
      console.info(`LightCraft native ${request.kind}: ${request.text}`);
    }
    if (!this.alive) {
      if (id > 0) {
        native.reply(id, false, 'cancelled', new ArrayBuffer(0));
      }
      return;
    }
    if (request.kind === 'error') {
      this.failure = request.text;
    } else if (request.kind === 'ready') {
      this.failure = '';
      this.revealEditor();
    } else if (request.kind === 'url') {
      this.context.startAbility({ action: 'ohos.want.action.viewData', uri: request.text })
        .catch((error: BusinessError) => {
          console.error(`External link: ${error.message}`);
        });
    } else if (request.kind === 'close') {
      this.context.terminateSelf();
    } else if (request.kind === 'open') {
      this.openPhotos(id);
    } else if (request.kind === 'open_library') {
      this.openLibrary(id);
    } else if (request.kind === 'export') {
      this.exportPhoto(id, request.text, data);
    } else if (request.kind === 'save_preset') {
      this.savePreset(id, request.text);
    } else if (request.kind === 'keyboard') {
      // The Rust worker reports a text-edit focus change; pop / retract the soft keyboard.
      // 总纲 §12：走 ArkTS inputMethod 锚点方案（C++ NAPI IME 只弹英文键盘，已移除）。
      this.setImeKeyboard(request.text === 'show');
    }
  }

  // ===================== 中文输入法（IME，总纲 §12） =====================
  // 鸿蒙软键盘中文走 InputMethod 框架回调，不经 XComponent 原始按键事件。
  // 顺序（真机实测，不可颠倒）：锚点获焦 → attach(true) → **attach 成功后**注册监听。

  private imeControllerOrGet(): inputMethod.InputMethodController | undefined {
    if (this.imeController) {
      return this.imeController;
    }
    try {
      const controller: inputMethod.InputMethodController = inputMethod.getController();
      this.imeController = controller;
      return controller;
    } catch (error) {
      console.error(`LightCraft IME controller failed: ${(error as Error).message}`);
      return undefined;
    }
  }

  private bindImeListeners(controller: inputMethod.InputMethodController): void {
    if (this.imeBound) {
      return;
    }
    try {
      // insertText = 已确认上屏文本；setPreviewText = 拼音组合态；finishTextPreview = 组合结束；
      // deleteLeft = 退格（组合态内由键盘自行处理）；sendFunctionKey = 回车；sendKeyboardStatus = 显隐。
      controller.on('insertText', (text: string): void => {
        // 提交即复位组合态标志，否则标志卡 true、后续 deleteLeft 被永久抑制。
        this.imeInComposition = false;
        this.sendIme(0, text);
      });
      controller.on('setPreviewText', (text: string, _range: inputMethod.Range): void => {
        this.imeInComposition = (text.length > 0);
      });
      controller.on('finishTextPreview', (): void => { this.imeInComposition = false; });
      controller.on('deleteLeft', (length: number): void => {
        if (!this.imeInComposition) { this.sendIme(1, ''); }
      });
      controller.on('sendFunctionKey', (_key: inputMethod.FunctionKey): void => {
        // 2016 = KEY_ENTER（与硬件路径一致：按下+释放）。
        this.sendKey(2016, 0);
        this.sendKey(2016, 1);
      });
      controller.on('sendKeyboardStatus', (status: inputMethod.KeyboardStatus): void => {
        this.imeShown = (status === inputMethod.KeyboardStatus.SHOW);
      });
      this.imeBound = true;
      console.info('LightCraft IME listeners bound');
    } catch (error) {
      console.warn(`LightCraft IME bind failed: ${(error as Error).message}`);
    }
  }

  private async setImeKeyboard(show: boolean): Promise<void> {
    if (!this.alive) {
      return;
    }
    const controller = this.imeControllerOrGet();
    if (!controller) {
      return;
    }
    if (show) {
      try {
        this.getUIContext().getFocusController().requestFocus('lightcraft-ime-anchor');
      } catch (error) {
        console.warn(`LightCraft IME anchor focus failed: ${(error as Error).message}`);
      }
      try {
        await controller.attach(true, this.imeTextConfig());
        this.imeAttached = true;
        this.imeShown = true;
        console.info('LightCraft IME attached');
      } catch (error) {
        console.warn(`LightCraft IME attach failed: ${(error as Error).message}`);
        try {
          await controller.showTextInput(inputMethod.RequestKeyboardReason.OTHER);
          this.imeAttached = true;
          this.imeShown = true;
        } catch (e2) {
          console.warn(`LightCraft IME show failed: ${(e2 as Error).message}`);
        }
      }
      if (this.imeAttached) {
        this.bindImeListeners(controller);
        try {
          // PC 模式/外接键盘下 attach(true) 可能只出现悬浮工具栏，TOUCH 理由尝试强制展开面板。
          await controller.showTextInput(inputMethod.RequestKeyboardReason.TOUCH);
        } catch (error) {
          console.warn(`LightCraft IME touch-show failed: ${(error as Error).message}`);
        }
      }
    } else {
      this.imeInComposition = false;
      try {
        if (this.imeAttached) { await controller.hideTextInput(); }
      } catch (error) {
        console.warn(`LightCraft IME hide failed: ${(error as Error).message}`);
      }
      try {
        if (this.imeAttached) { await controller.detach(); }
      } catch (error) {
        // 未绑定 / 重复 detach：忽略。
      }
      this.imeAttached = false;
      this.imeShown = false;
      // detach 后把焦点还给 XComponent，硬件快捷键才继续到达画布（总纲 §12.4 ④）。
      try {
        this.getUIContext().getFocusController().requestFocus('lightcraft-editor');
      } catch (error) {
        console.warn(`LightCraft focus restore failed: ${(error as Error).message}`);
      }
    }
  }

  private imeTextConfig(): inputMethod.TextConfig {
    return {
      inputAttribute: {
        textInputType: inputMethod.TextInputType.TEXT,
        enterKeyType: inputMethod.EnterKeyType.NEWLINE,
        consumeKeyEvents: true,
      },
    };
  }

  // action: 0 = 上屏文本（Rust → Event::Text），1 = 退格（Rust → Key::Backspace）。
  private sendIme(action: number, text: string): void {
    if (!this.alive) {
      return;
    }
    native.input(JSON.stringify({ kind: 'ime', action, text }));
  }

  private sendKey(code: number, action: number): void {
    if (!this.alive) {
      return;
    }
    native.input(JSON.stringify({ kind: 'key', code, action, text: '' }));
  }

  private revealEditor(): void {
    if (!this.startupVisible || this.startupFading) {
      return;
    }
    this.startupFading = true;
    const generation = this.generation;
    this.getUIContext().animateTo({
      duration: 320,
      curve: Curve.EaseOut,
      onFinish: (): void => {
        if (!this.alive || generation !== this.generation) {
          return;
        }
        this.startupVisible = false;
        this.restoreFocus();
      }
    }, (): void => {
      this.startupOpacity = 0;
      this.startupScale = 0.98;
    });
  }

  private restoreFocus(): void {
    if (this.alive && this.initialized) {
      this.getUIContext().getFocusController().requestFocus('lightcraft-editor');
    }
  }

  private async openPhotos(id: number): Promise<void> {
    let generation = this.generation;
    try {
      // The document picker covers photos and camera-RAW alike (the gallery picker hides RAW).
      let uris = await this.selectDocumentUris();
      if (!this.alive || generation !== this.generation || uris.length === 0) {
        native.reply(id, false, 'cancelled', new ArrayBuffer(0));
        return;
      }
      let paths: string[] = [];
      for (let uri of uris) {
        let p = new fileUri.FileUri(uri).path;
        if (p.length > 0) {
          paths.push(p);
        }
      }
      native.reply(id, true, JSON.stringify(paths), new ArrayBuffer(0));
      this.restoreFocus();
    } catch (error) {
      native.reply(id, false, (error as Error).message, new ArrayBuffer(0));
      this.restoreFocus();
    }
  }

  private async openLibrary(id: number): Promise<void> {
    let generation = this.generation;
    try {
      let options = new picker.DocumentSelectOptions();
      options.selectMode = picker.DocumentSelectMode.FOLDER;
      let uris = await new picker.DocumentViewPicker(this.context).select(options);
      if (!this.alive || generation !== this.generation || uris.length === 0) {
        native.reply(id, false, 'cancelled', new ArrayBuffer(0));
        return;
      }
      let path = new fileUri.FileUri(uris[0]).path;
      native.reply(id, true, path, new ArrayBuffer(0));
      this.restoreFocus();
    } catch (error) {
      native.reply(id, false, (error as Error).message, new ArrayBuffer(0));
      this.restoreFocus();
    }
  }

  private async exportPhoto(id: number, suggested: string, bytes: ArrayBuffer): Promise<void> {
    let generation = this.generation;
    try {
      let name = basename(suggested);
      let options = new picker.DocumentSaveOptions();
      options.newFileNames = name.length > 0 ? [name] : undefined;
      let uris = await new picker.DocumentViewPicker(this.context).save(options);
      if (!this.alive || generation !== this.generation || uris.length === 0) {
        native.reply(id, false, 'cancelled', new ArrayBuffer(0));
        return;
      }
      this.exportUri = uris[0];
      await this.writeBytes(uris[0], bytes);
      native.reply(id, true, basename(suggested), new ArrayBuffer(0));
      this.restoreFocus();
    } catch (error) {
      native.reply(id, false, (error as Error).message, new ArrayBuffer(0));
      this.restoreFocus();
    }
  }

  private async savePreset(id: number, suggested: string): Promise<void> {
    let generation = this.generation;
    try {
      let name = basename(suggested).length > 0 ? basename(suggested) : 'preset.lcpreset';
      let options = new picker.DocumentSaveOptions();
      options.newFileNames = [name];
      let uris = await new picker.DocumentViewPicker(this.context).save(options);
      if (!this.alive || generation !== this.generation || uris.length === 0) {
        native.reply(id, false, 'cancelled', new ArrayBuffer(0));
        return;
      }
      let path = new fileUri.FileUri(uris[0]).path;
      native.reply(id, true, path, new ArrayBuffer(0));
      this.restoreFocus();
    } catch (error) {
      native.reply(id, false, (error as Error).message, new ArrayBuffer(0));
      this.restoreFocus();
    }
  }

  private async writeBytes(uri: string, bytes: ArrayBuffer): Promise<void> {
    let file = await fileIo.open(uri, fileIo.OpenMode.READ_WRITE | fileIo.OpenMode.CREATE | fileIo.OpenMode.TRUNC);
    try {
      await fileIo.truncate(file.fd, 0);
      let offset = 0;
      while (offset < bytes.byteLength) {
        let chunk = bytes.slice(offset, Math.min(offset + 1024 * 1024, bytes.byteLength));
        let written = await fileIo.write(file.fd, chunk);
        if (written <= 0) {
          throw new Error('incomplete file write');
        }
        offset += written;
      }
      await fileIo.fsync(file.fd);
    } finally {
      await fileIo.close(file);
    }
  }

  private async selectDocumentUris(): Promise<Array<string>> {
    let options = new picker.DocumentSelectOptions();
    options.maxSelectNumber = 1;
    return await new picker.DocumentViewPicker(this.context).select(options);
  }

  build() {
    Stack() {
      if (this.initialized) {
        XComponent({ id: 'lightcraft-native', type: XComponentType.SURFACE, libraryname: 'lightcraft' })
          .width('100%')
          .height('100%')
          .onLoad((): void => {
            this.restoreFocus();
          })
          .id('lightcraft-editor')
          .focusable(true)
          .defaultFocus(true)
          .onBlur((): void => {
            let input = new NativeInput();
            input.kind = 'blur';
            native.input(JSON.stringify(input));
          })
      }
      // 隐藏的 IME 锚点：输入法框架只认「获得焦点的编辑组件」为可输入位置，
      // attach 前必须先聚焦它（总纲 §12 官方自定义编辑框方案）。
      Text('')
        .id('lightcraft-ime-anchor')
        .focusable(true)
        .width(1).height(1)
        .opacity(0)
        .hitTestBehavior(HitTestMode.None)
        .onKeyEvent((event: KeyEvent): boolean => {
          // 锚点持焦期间硬件键事件派发到此处。只拦截 Backspace(2055)/ForwardDel(2071)
          // 并转发 native（Rust 已映射为 egui Key::Backspace/Delete）；其余按键保持
          // 系统原路径（return false），避免双输入。
          if (!this.alive) {
            return false;
          }
          const down: boolean = event.type === KeyType.Down;
          if (event.keyCode === 2055 || event.keyCode === 2071) {
            this.sendKey(event.keyCode, down ? 0 : 1);
            return true;
          }
          return false;
        })
      if (this.startupVisible) {
        Column() {
          Column({ space: 18 }) {
            Image($r('app.media.app_icon')).width(76).height(76).borderRadius(18)
            Text('LightCraft').fontSize(30).fontWeight(FontWeight.Medium).fontColor('#F4F4F5')
            Row({ space: 10 }) {
              LoadingProgress().width(18).height(18).color('#A5BFFF')
              Text(this.initialized ? '正在启动编辑器…' : '正在准备运行环境…')
                .fontSize(14).fontColor('#B8BAC2')
            }
          }.scale({ x: this.startupScale, y: this.startupScale })
        }
        .width('100%')
        .height('100%')
        .justifyContent(FlexAlign.Center)
        .backgroundColor('#1E1E1E')
        .opacity(this.startupOpacity)
        .hitTestBehavior(HitTestMode.Block)
        .accessibilityText('LightCraft 正在启动')
      }
      if (this.failure.length > 0) {
        Column() {
          Text('LightCraft 原生运行错误').fontSize(20).fontColor('#FFFFFF')
          Text(this.failure).fontSize(14).fontColor('#FFFFFF').margin({ top: 12 })
          if (!this.initialized) {
            Button('重试').onClick((): void => {
              this.failure = '';
              this.initializeHost(this.generation);
            })
          } else {
            Button('关闭提示').onClick((): void => {
              this.failure = '';
            })
          }
        }.padding(24).backgroundColor('#DD262626').borderRadius(8).width('80%')
      }
    }.width('100%').height('100%').backgroundColor('#1E1E1E')
  }
}
