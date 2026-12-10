import { Device } from '../entity/Device';
import { KeyCode, ControlPacket } from '../client/tools/ControlPacket';
import { KeyboardUhidController } from '../client/tools/KeyboardUhidController';
import { LoggerControlPage } from '../helper/Logger';
import { NativeStreamClient, NativeStreamListener } from '../client/tools/NativeStreamClient';
import { ServerManager } from '../helper/ServerManager';
import { ClientSessionManager } from '../helper/ClientSessionManager';
import { AdbTransferCancellationController, AdbTransferService } from '../helper/AdbTransferService';
import { HdsImmersiveHelper } from '../helper/HdsImmersiveHelper';
import { REMOTE_UNLOCK_CANCELLED_ERROR, RemoteLockState, RemoteUnlockHelper } from '../helper/RemoteUnlockHelper';
import { RemoteUnlockPasswordDialog } from '../components/RemoteUnlockPasswordDialog';
import { TransferCenterSheetView } from '../components/TransferCenterSheetView';
import { AdbConsoleView } from '../components/AdbConsoleView';
import { AdbExecOutcome } from '../entity/AdbCommand';
import { AdbCommandExecutor } from '../helper/AdbCommandExecutor';
import {
  TRANSFER_CENTER_OPEN_REQUEST_KEY,
  TransferTaskManager,
  TransferTaskType
} from '../helper/TransferTaskManager';
import {
  compareRemoteFileEntries,
  getRemoteParentPath,
  normalizeRemoteDirectoryPath
} from '../helper/RemoteFileBrowserHelper';
import window from '@ohos.window';
import display from '@ohos.display';

import { common, ConfigurationConstant } from '@kit.AbilityKit';
import { inputDevice } from '@kit.InputKit';
import { picker } from '@kit.CoreFileKit';
import { HdsNavigation, HdsNavigationTitleMode } from '@kit.UIDesignKit';
import fs from '@ohos.file.fs';
import pasteboard from '@ohos.pasteboard';
import * as libscrcpy from 'libscrcpy_native.so';

interface FabActionItem {
  id: string;
  symbol?: Resource;
  usesPasteButton?: boolean;
  rawfileIcon?: string;
}

interface FabAngleRange {
  start: number;
  end: number;
}

interface FabOrbitPosition {
  x: number;
  y: number;
  progress: number;
}

interface FabOrbitSlot {
  ringIndex: number;
  itemIndex: number;
  itemCount: number;
}

/** Native context supplied by the SURFACE XComponent onLoad callback. */
interface NativeXComponentContext {
  registerNativeXComponent(): boolean;
}

@Entry
@Component
struct ControlPage {
  @State device?: Device = undefined;
  @State surfaceId: string = '';
  @State videoWidth: number = 1920;
  @State videoHeight: number = 1080;
  @State containerWidth: number = 0;    // 容器宽度(vp)
  @State containerHeight: number = 0;   // 容器高度(vp)
  @State displayXComponentWidth: number = 0; // 计算后的显示宽度
  @State displayXComponentHeight: number = 0; // 计算后的显示高度

  // 手动横竖屏状态
  @State isLandscape: boolean = false;
  private appliedAutoOrientation: string = '';
  private isManualRotateMode: boolean = false;
  private orientationBeforeManualRotate: window.Orientation = window.Orientation.AUTO_ROTATION_RESTRICTED;
  private homeDisplayOrientation?: display.Orientation;

  @State isConnected: boolean = false;
  @State connectionStatus: string = '';
  @State showLoading: boolean = true;
  @State renderVideoSurface: boolean = true;

  // 悬浮按钮状态
  @State showControlPanel: boolean = false;  // 控制面板是否展开
  @State fabExpandProgress: number = 0;
  @State fabPanelTransitioning: boolean = false;
  @State fabX: number = 0; // 悬浮按钮X位置
  @State fabY: number = 0; // 悬浮按钮Y位置
  @State checkFabPosition: boolean = false; // 是否需要初始化位置
  @State fabDockedLeft: boolean = false; // 悬浮按钮是否吸附在左侧

  // Native Client 实例
  private nativeClient?: NativeStreamClient;
  private serverJarData: ArrayBuffer | null = null;
  private remoteLockStateJarData: ArrayBuffer | null = null;
  private isStarted: boolean = false;
  private isInitializingClient: boolean = false;
  private isStartingSession: boolean = false;
  private xComponentController: XComponentController = new XComponentController();
  private surfaceReady: boolean = false;
  private context?: common.UIAbilityContext;
  private autoHideTimer: number = -1;
  private readonly FAB_SIZE = 30; // 悬浮按钮大小
  private readonly FAB_ACTION_SIZE = 40;
  private readonly FAB_RING_BASE_RADIUS = 58;
  private readonly FAB_RING_GAP = 60;
  private readonly FAB_INNER_RING_ANGLE_STEP = 48;
  private readonly FAB_OUTER_RING_ANGLE_STEP = 22;
  private readonly BOTTOM_SAFE_AREA = 28; // 底部安全区域高度(系统导航条)
  private readonly KEYBOARD_FOCUS_ID: string = 'control_page_keyboard_root';
  // 临时存储拖动开始时的位置
  private dragStartX: number = 0;
  private dragStartY: number = 0;
  private hasReceivedFirstFrame: boolean = false;
  private autoUnlockInFlight: boolean = false;
  private activeAutoUnlockClient?: NativeStreamClient;
  private pendingAutoUnlockClient?: NativeStreamClient;
  private credentialSubmittedAutoUnlockClient?: NativeStreamClient;
  private manualUnlockClient?: NativeStreamClient;
  private manualUnlockDialog?: CustomDialogController;
  private reopenManualUnlockPasswordScreen: boolean = false;
  private manualUnlockPromptTimer: number = -1;
  private readonly MANUAL_UNLOCK_PROMPT_TIMEOUT_MS: number = 10000;
  @State private showManualUnlockPrompt: boolean = false;
  @State private manualUnlockInFlight: boolean = false;
  private isTransferBusy: boolean = false;
  @StorageLink(TRANSFER_CENTER_OPEN_REQUEST_KEY) @Watch('onTransferCenterOpenRequestChange')
  private transferCenterOpenRequested: boolean = false;
  @State showTransferCenterSheet: boolean = false;
  @State showAdbConsole: boolean = false;
  @State private adbConsoleManageMode: boolean = false;
  @State private adbCommandExecuting: boolean = false;
  private readonly transferManager: TransferTaskManager = TransferTaskManager.getInstance();
  private keyboardUhid?: KeyboardUhidController;
  private isKeyboardUhidInitializing: boolean = false;
  private inputDeviceChangeListener?: (data: inputDevice.DeviceListener) => void;
  private keyboardSyncToken: number = 0;
  private isKeyboardAvailabilitySyncing: boolean = false;
  private keyboardAvailabilityResyncRequested: boolean = false;
  private physicalAlphabeticKeyboardIds: Set<number> = new Set<number>();
  private readonly REMOTE_BROWSER_MODE_PULL: number = 0;
  private readonly REMOTE_BROWSER_MODE_SEND: number = 1;
  @State showPullFileBrowser: boolean = false;
  @State remoteBrowserMode: number = 0;
  @State remoteDirectoryPath: string = '/sdcard/';
  @State remoteDirectoryEntries: Array<libscrcpy.RemoteFileEntry> = [];
  @State remoteDirectoryLoading: boolean = false;
  @State remoteDirectoryError: string = '';
  private remoteBrowserScroller: Scroller = new Scroller();
  private pendingRemoteDirectoryResolve?: (value: string | undefined) => void;
  private remoteBrowserHandingOff: boolean = false;
  private remoteBrowserRequestToken: number = 0;
  @State stepTime: number = 0;
  private stepTimer: number = -1;
  private readonly MAX_RECONNECT_ATTEMPTS: number = 3;
  private readonly RECONNECT_DELAYS_MS: number[] = [1000, 2000, 4000];
  private reconnectAttempt: number = 0;
  private isReconnecting: boolean = false;
  private reconnectTimer: number = -1;
  private lastDisconnectWasUserInitiated: boolean = false;
  private isHandlingTerminalSession: boolean = false;
  private hasRestoredWindow: boolean = false;

  private describeDisplayOrientation(orientation?: display.Orientation): string {
    switch (orientation) {
      case display.Orientation.PORTRAIT:
        return 'PORTRAIT';
      case display.Orientation.LANDSCAPE:
        return 'LANDSCAPE';
      case display.Orientation.PORTRAIT_INVERTED:
        return 'PORTRAIT_INVERTED';
      case display.Orientation.LANDSCAPE_INVERTED:
        return 'LANDSCAPE_INVERTED';
      default:
        return orientation === undefined ? 'undefined' : `UNKNOWN(${orientation})`;
    }
  }

  private describeWindowOrientation(orientation: window.Orientation): string {
    switch (orientation) {
      case window.Orientation.PORTRAIT:
        return 'PORTRAIT';
      case window.Orientation.LANDSCAPE:
        return 'LANDSCAPE';
      case window.Orientation.LANDSCAPE_INVERTED:
        return 'LANDSCAPE_INVERTED';
      case window.Orientation.AUTO_ROTATION_RESTRICTED:
        return 'AUTO_ROTATION_RESTRICTED';
      case window.Orientation.AUTO_ROTATION_LANDSCAPE:
        return 'AUTO_ROTATION_LANDSCAPE';
      case window.Orientation.USER_ROTATION_PORTRAIT:
        return 'USER_ROTATION_PORTRAIT';
      case window.Orientation.USER_ROTATION_LANDSCAPE:
        return 'USER_ROTATION_LANDSCAPE';
      case window.Orientation.USER_ROTATION_PORTRAIT_INVERTED:
        return 'USER_ROTATION_PORTRAIT_INVERTED';
      case window.Orientation.USER_ROTATION_LANDSCAPE_INVERTED:
        return 'USER_ROTATION_LANDSCAPE_INVERTED';
      default:
        return `UNKNOWN(${orientation})`;
    }
  }

  private resolveCurrentOrientationStrategy(): window.Orientation {
    if (this.appliedAutoOrientation === 'portrait') {
      return window.Orientation.PORTRAIT;
    }
    if (this.appliedAutoOrientation === 'landscape') {
      return window.Orientation.AUTO_ROTATION_LANDSCAPE;
    }
    return window.Orientation.AUTO_ROTATION_RESTRICTED;
  }

  // Start the step timer (resets count)
  private startStepTimer() {
    this.stopStepTimer();

    this.stepTime = 0;
    this.stepTimer = setInterval(() => {
      this.stepTime++;
    }, 1000);
  }

  private getFabActions(): Array<FabActionItem> {
    return [
      { id: 'notifications', rawfileIcon: 'arrow-down-from-line-left-light.svg' },
      { id: 'back', symbol: $r('sys.symbol.arrow_left') },
      { id: 'home', symbol: $r('sys.symbol.house') },
      { id: 'recent', symbol: $r('sys.symbol.square') },
      { id: 'settings', rawfileIcon: 'arrow-down-from-line-right-light.svg' },
      { id: 'disconnect', symbol: $r('sys.symbol.xmark') },
      { id: 'install', symbol: $r('sys.symbol.more') },
      { id: 'rotate', symbol: $r('sys.symbol.rectangle_rotate') },
      { id: 'send', symbol: $r('sys.symbol.arrow_right_folder_circle') },
      { id: 'pull', symbol: $r('sys.symbol.arrow_right_folder_circle') },
      { id: 'clipboard', usesPasteButton: true },
      { id: 'adb', rawfileIcon: 'terminal-light.svg' },
    ];
  }

  private getFabOrbitSlot(actionIndex: number, totalCount: number): FabOrbitSlot {
    if (actionIndex < 5) {
      return { ringIndex: 0, itemIndex: actionIndex, itemCount: Math.min(5, totalCount) };
    }
    if (actionIndex < totalCount) {
      const secondRingCount = Math.max(totalCount - 5, 0);
      return { ringIndex: 1, itemIndex: actionIndex - 5, itemCount: secondRingCount };
    }
    return {
      ringIndex: 2,
      itemIndex: 0,
      itemCount: 0
    };
  }

  private clampValue(value: number, min: number, max: number): number {
    return Math.min(max, Math.max(min, value));
  }

  private getFabRingAngleRange(ringIndex: number): FabAngleRange {
    if (ringIndex === 0) {
      if (this.fabDockedLeft) {
        return { start: 270, end: 90 };
      }
      return { start: 90, end: 270 };
    }
    if (ringIndex === 1) {
      if (this.fabDockedLeft) {
        return { start: 300, end: 60 };
      }
      return { start: 120, end: 240 };
    }
    if (this.fabDockedLeft) {
      return { start: 315, end: 45 };
    }
    return { start: 135, end: 225 };
  }

  private getFabOrbitItemProgress(ringIndex: number, itemIndex: number): number {
    const start = ringIndex * 0.16 + itemIndex * 0.04;
    const end = start + 0.34;
    return this.clampValue((this.fabExpandProgress - start) / (end - start), 0, 1);
  }

  private isFabPanelInteractiveExpanded(): boolean {
    return this.showControlPanel || this.fabPanelTransitioning || this.fabExpandProgress > 0.01;
  }

  private isDarkColorMode(): boolean {
    try {
      const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
      return ctx.config.colorMode === ConfigurationConstant.ColorMode.COLOR_MODE_DARK;
    } catch (_err) {
      return false;
    }
  }

  private getBottomPullDownIconName(isLeft: boolean): string {
    if (this.isDarkColorMode()) {
      return isLeft ? 'arrow-down-from-line-left-light.svg' : 'arrow-down-from-line-right-light.svg';
    }
    return isLeft ? 'arrow-down-from-line-left.svg' : 'arrow-down-from-line-right.svg';
  }

  private getFabOrbitRadius(ringIndex: number): number {
    return this.FAB_RING_BASE_RADIUS + ringIndex * this.FAB_RING_GAP;
  }

  private getFabOrbitPosition(ringIndex: number, itemIndex: number, itemCount: number): FabOrbitPosition {
    const angleRange = this.getFabRingAngleRange(ringIndex);
    const normalizedEnd = angleRange.end < angleRange.start ? angleRange.end + 360 : angleRange.end;
    const displayItemIndex = this.fabDockedLeft ? itemCount - 1 - itemIndex : itemIndex;
    let rawAngle: number;
    if (itemCount > 1) {
      const progress = displayItemIndex / (itemCount - 1);
      rawAngle = angleRange.start + (normalizedEnd - angleRange.start) * progress;
    } else {
      const centerAngle = (angleRange.start + normalizedEnd) / 2;
      rawAngle = centerAngle;
    }
    const angle = this.clampValue(rawAngle, angleRange.start, normalizedEnd) % 360;
    const progress = this.getFabOrbitItemProgress(ringIndex, itemIndex);
    const radius = this.getFabOrbitRadius(ringIndex) * progress;
    const radians = angle * Math.PI / 180;
    return {
      x: Math.cos(radians) * radius,
      y: Math.sin(radians) * radius,
      progress
    };
  }

  private getFabCenterX(): number {
    return this.fabX + this.FAB_SIZE / 2;
  }

  private getFabCenterY(): number {
    return this.fabY + this.FAB_SIZE / 2;
  }

  private getFabActionPosition(actionIndex: number, totalCount: number): FabOrbitPosition {
    const slot = this.getFabOrbitSlot(actionIndex, totalCount);
    const orbitPosition = this.getFabOrbitPosition(slot.ringIndex, slot.itemIndex, slot.itemCount);
    return {
      x: this.getFabCenterX() + orbitPosition.x - this.FAB_ACTION_SIZE / 2,
      y: this.getFabCenterY() + orbitPosition.y - this.FAB_ACTION_SIZE / 2,
      progress: orbitPosition.progress
    };
  }

  private getFabActionX(actionIndex: number, totalCount: number): number {
    return this.getFabActionPosition(actionIndex, totalCount).x;
  }

  private getFabActionY(actionIndex: number, totalCount: number): number {
    return this.getFabActionPosition(actionIndex, totalCount).y;
  }

  private getFabActionProgress(actionIndex: number, totalCount: number): number {
    return this.getFabActionPosition(actionIndex, totalCount).progress;
  }

  private collapseControlPanel(startAutoHide: boolean = true): void {
    this.fabPanelTransitioning = true;
    this.showControlPanel = false;
    this.getUIContext().animateTo({ duration: 220, curve: Curve.EaseInOut }, () => {
      this.fabExpandProgress = 0;
    });
    setTimeout(() => {
      this.fabPanelTransitioning = false;
    }, 240);
    if (startAutoHide) {
      this.startAutoHideTimer();
    }
  }

  private expandControlPanel(): void {
    this.fabPanelTransitioning = true;
    this.showControlPanel = true;
    this.clearAutoHideTimer();
    this.getUIContext().animateTo({ duration: 420, curve: Curve.FastOutSlowIn }, () => {
      this.fabExpandProgress = 1;
    });
    setTimeout(() => {
      this.fabPanelTransitioning = false;
    }, 440);
  }

  private handleFabAction(actionId: string): void {
    this.collapseControlPanel(false);
    switch (actionId) {
      case 'back':
        this.sendKeyToWorker(KeyCode.KEYCODE_BACK);
        return;
      case 'home':
        this.sendKeyToWorker(KeyCode.KEYCODE_HOME);
        return;
      case 'recent':
        this.sendKeyToWorker(KeyCode.KEYCODE_APP_SWITCH);
        return;
      case 'notifications':
        this.expandNotificationPanel();
        this.startAutoHideTimer();
        return;
      case 'settings':
        this.expandSettingsPanel();
        this.startAutoHideTimer();
        return;
      case 'rotate':
        void this.toggleRotateFromFab();
        return;
      case 'send':
        void this.handleSendFile();
        return;
      case 'pull':
        void this.openPullFileBrowser();
        return;
      case 'install':
        void this.handleInstallPackage();
        return;
      case 'adb':
        this.keyboardUhid?.resetAll();
        this.clearAutoHideTimer();
        LoggerControlPage.info('[ControlPage] Open ADB command sheet');
        this.showAdbConsole = true;
        return;
      case 'disconnect':
        this.exitPage();
        return;
      default:
        this.startAutoHideTimer();
        return;
    }
  }

  private async toggleRotateFromFab(): Promise<void> {
    try {
      const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
      const windowClass = await window.getLastWindow(ctx);
      if (!this.isManualRotateMode) {
        this.orientationBeforeManualRotate = this.resolveCurrentOrientationStrategy();
        this.isManualRotateMode = true;
        this.isLandscape = true;
        await windowClass.setPreferredOrientation(window.Orientation.AUTO_ROTATION_LANDSCAPE);
        LoggerControlPage.info(
          `[ControlPage] manual rotate enabled restoreTarget=${this.orientationBeforeManualRotate} (${this.describeWindowOrientation(this.orientationBeforeManualRotate)})`
        );
      } else {
        const restoreOrientation = this.orientationBeforeManualRotate;
        this.isManualRotateMode = false;
        await windowClass.setPreferredOrientation(restoreOrientation);
        this.isLandscape = restoreOrientation === window.Orientation.AUTO_ROTATION_LANDSCAPE;
        LoggerControlPage.info(
          `[ControlPage] manual rotate disabled restoreOrientation=${restoreOrientation} (${this.describeWindowOrientation(restoreOrientation)})`
        );
      }
      this.getUIContext().getPromptAction().showToast({ message: $r('app.string.rotate_screen') });
    } catch (err) {
      LoggerControlPage.error('Save rotation failed', err);
    } finally {
      this.startAutoHideTimer();
    }
  }

  @Builder
  private FabPasteActionNode(actionIndex: number, totalCount: number) {
    Stack() {
      PasteButton({ icon: PasteIconStyle.LINES, buttonType: ButtonType.Circle })
        .width(this.FAB_ACTION_SIZE)
        .height(this.FAB_ACTION_SIZE)
        .backgroundColor('#A6000000')
        .borderRadius(this.FAB_ACTION_SIZE / 2)
        .onClick(async (_event: ClickEvent, result: PasteButtonOnClickResult, error?: BusinessError<void>) => {
          try {
            if (result !== PasteButtonOnClickResult.SUCCESS) {
              LoggerControlPage.error(
                `[ControlPage] PasteButton click failed: result=${result}, errCode=${error?.code ?? 'unknown'}, errMessage=${error?.message ?? 'unknown'}`
              );
              this.getUIContext().getPromptAction().showToast({ message: $r('app.string.paste_failed') });
              return;
            }

            const systemPasteboard = pasteboard.getSystemPasteboard();
            const hasData = await systemPasteboard.hasData();
            if (!hasData) {
              this.getUIContext().getPromptAction().showToast({ message: $r('app.string.clipboard_empty') });
              this.startAutoHideTimer();
              return;
            }
            const pasteData = await systemPasteboard.getData();
            const text = pasteData.getPrimaryText();
            if (text && this.nativeClient) {
              const packet = ControlPacket.createSetClipboard(text, 0n, true);
              this.nativeClient.sendControl(packet);
              this.getUIContext().getPromptAction().showToast({ message: $r('app.string.clipboard_synced') });
            } else {
              this.getUIContext().getPromptAction().showToast({ message: $r('app.string.clipboard_no_text') });
            }
          } catch (err) {
            LoggerControlPage.error('Paste failed:', err);
            this.getUIContext().getPromptAction().showToast({ message: $r('app.string.paste_failed') });
          } finally {
            this.collapseControlPanel();
          }
        })
    }
    .width(this.FAB_ACTION_SIZE)
    .height(this.FAB_ACTION_SIZE)
    .opacity(this.getFabActionProgress(actionIndex, totalCount))
    .scale({
      x: 0.76 + this.getFabActionProgress(actionIndex, totalCount) * 0.24,
      y: 0.76 + this.getFabActionProgress(actionIndex, totalCount) * 0.24
    })
    .position({
      x: this.getFabActionX(actionIndex, totalCount),
      y: this.getFabActionY(actionIndex, totalCount)
    })
  }

  @Builder
  private FabSymbolActionNode(item: FabActionItem, actionIndex: number, totalCount: number) {
    Button() {
      if (item.rawfileIcon) {
        Image($rawfile(item.rawfileIcon))
          .width(18)
          .height(18)
      } else if (item.id === 'pull') {
        SymbolGlyph(item.symbol!)
          .fontSize(20)
          .fontColor(['#FFFFFF'])
          .scale({ x: -1, y: 1 })
      } else {
        SymbolGlyph(item.symbol!)
          .fontSize(item.id === 'back' ? 24 : 22)
          .fontColor(['#FFFFFF'])
      }
    }
    .width(this.FAB_ACTION_SIZE)
    .height(this.FAB_ACTION_SIZE)
    .id(`fab_action_${item.id}`)
    .backgroundColor(item.id === 'disconnect' ? '#D94A3A' : '#B3000000')
    .borderRadius(this.FAB_ACTION_SIZE / 2)
    .border({ width: 1, color: '#33FFFFFF' })
    .shadow({ radius: 8, color: '#2E000000', offsetX: 0, offsetY: 3 })
    .accessibilityText(item.id === 'adb' ? this.getResString($r('app.string.adb_console_title')) : item.id)
    .opacity(this.getFabActionProgress(actionIndex, totalCount))
    .scale({
      x: 0.76 + this.getFabActionProgress(actionIndex, totalCount) * 0.24,
      y: 0.76 + this.getFabActionProgress(actionIndex, totalCount) * 0.24
    })
    .position({
      x: this.getFabActionX(actionIndex, totalCount),
      y: this.getFabActionY(actionIndex, totalCount)
    })
    .onClick(() => {
      this.handleFabAction(item.id);
    })
  }

  @Builder
  private FabCenterGlowNode() {
    Circle()
      .width(34 + this.fabExpandProgress * 78)
      .height(34 + this.fabExpandProgress * 78)
      .fill('#0FFFFFFF')
      .opacity(this.fabExpandProgress * 0.55)
      .position({
        x: this.getFabCenterX() - (34 + this.fabExpandProgress * 78) / 2,
        y: this.getFabCenterY() - (34 + this.fabExpandProgress * 78) / 2
      })
  }

  @Builder
  private ManualUnlockPrompt() {
    Row({ space: 2 }) {
      Button() {
        Row({ space: 8 }) {
          if (this.manualUnlockInFlight) {
            LoadingProgress()
              .width(18)
              .height(18)
              .color($r('app.color.btn_primary'))
          } else {
            SymbolGlyph($r('sys.symbol.lock_open'))
              .fontSize(18)
              .fontColor([$r('app.color.btn_primary')])
          }
          Text(this.manualUnlockInFlight
            ? $r('app.string.remote_manual_unlock_in_progress')
            : $r('app.string.remote_manual_unlock'))
            .fontSize(14)
            .fontWeight(FontWeight.Medium)
            .fontColor($r('app.color.text_primary'))
        }
        .padding({ left: 14, right: 10 })
      }
      .id('remote_unlock_prompt')
      .height(42)
      .backgroundColor(Color.Transparent)
      .enabled(!this.manualUnlockInFlight)
      .onClick((): void => this.openManualUnlockDialog())

      Button() {
        SymbolGlyph($r('sys.symbol.xmark'))
          .fontSize(14)
          .fontColor([$r('app.color.text_secondary')])
      }
      .id('remote_unlock_dismiss')
      .width(36)
      .height(42)
      .backgroundColor(Color.Transparent)
      .accessibilityText($r('app.string.about_close'))
      .onClick((): void => this.dismissManualUnlockPrompt())
    }
    .height(44)
    .padding({ right: 4 })
    .backgroundColor($r('app.color.bg_card'))
    .borderRadius(22)
    .shadow({ radius: 12, color: '#33000000', offsetX: 0, offsetY: 3 })
    .position({ x: '50%', y: '72%' })
    .markAnchor({ x: '50%', y: '50%' })
    .zIndex(this.showLoading ? 101 : 0)
  }

  @Builder
  private MainFabNode() {
    Column()
      .width(this.FAB_SIZE)
      .height(this.FAB_SIZE)
      .backgroundColor(this.showControlPanel ? '#FFFFFF' : '#B0FFFFFF')
      .borderRadius(this.FAB_SIZE / 2)
      .border({ width: 2, color: '#80FFFFFF' })
      .shadow({ radius: 8, color: '#40000000', offsetX: 0, offsetY: 2 })
      .scale({ x: 1 + this.fabExpandProgress * 0.08, y: 1 + this.fabExpandProgress * 0.08 })
      .position({
        x: this.fabX,
        y: this.fabY
      })
      .onClick(() => {
        this.toggleControlPanel();
      })
      .gesture(
        PanGesture({ fingers: 1, direction: PanDirection.All })
          .onActionStart((_: GestureEvent) => {
            this.clearAutoHideTimer();
            this.showControlPanel = false;
            this.fabExpandProgress = 0;
            this.dragStartX = this.fabX;
            this.dragStartY = this.fabY;
          })
          .onActionUpdate((event: GestureEvent) => {
            if (this.containerWidth > 0) {
              this.fabX = this.dragStartX + event.offsetX;
              this.fabY = this.dragStartY + event.offsetY;
            }
          })
          .onActionEnd((_: GestureEvent) => {
            if (this.containerWidth > 0) {
              const midX = this.containerWidth / 2;
              const isLeft = this.fabX < midX;
              const dockX = isLeft ? 20 : this.containerWidth - this.FAB_SIZE - 20;

              let targetY = this.fabY;
              if (targetY < 50) targetY = 50;
              const maxY = this.containerHeight - this.FAB_SIZE - this.BOTTOM_SAFE_AREA;
              if (targetY > maxY) targetY = maxY;

              this.getUIContext().animateTo({ duration: 300, curve: Curve.FastOutSlowIn }, () => {
                this.fabDockedLeft = isLeft;
                this.fabX = dockX;
                this.fabY = targetY;
              });

              this.startAutoHideTimer();
            }
          })
      )
      // 绑定到始终存在的主悬浮节点；与传输中心、文件浏览分别使用独立宿主。
      .bindSheet($$this.showAdbConsole, this.AdbConsoleContent(), {
        height: '100%',
        detents: ['100%'],
        preferType: SheetType.BOTTOM,
        showClose: false,
        dragBar: true,
        backgroundColor: $r('app.color.bg_primary'),
        onAppear: (): void => {
          LoggerControlPage.info('[ControlPage] ADB command sheet appeared');
        },
        onWillDismiss: (action: DismissSheetAction): void => {
          if (this.adbConsoleManageMode &&
            (action.reason === DismissReason.PRESS_BACK || action.reason === DismissReason.SLIDE)) {
            this.adbConsoleManageMode = false;
            return;
          }
          action.dismiss();
        },
        onDisappear: (): void => {
          this.showAdbConsole = false;
          this.adbConsoleManageMode = false;
          this.startAutoHideTimer();
          this.requestKeyboardFocus();
        }
      })
  }

  // Stop the step timer
  private stopStepTimer() {
    if (this.stepTimer !== -1) {
      clearInterval(this.stepTimer);
      this.stepTimer = -1;
    }
  }

  // Helper to update status and restart timer
  private updateConnectionStatus(status: string) {
    this.connectionStatus = status;
    this.startStepTimer();
  }

  private applyWaitingForFirstFrameStatus(): void {
    this.connectionStatus = this.getResString($r('app.string.waiting_first_frame_status'));
  }

  private applyConnectedStatus(): void {
    this.stopStepTimer();
    this.connectionStatus = this.getResString($r('app.string.control_connected'));
    this.startAutoHideTimer();
    this.showLoading = false;
  }

  private buildReconnectStatus(): string {
    return `${this.getResString($r('app.string.reconnecting_status'))} (${this.reconnectAttempt}/${this.MAX_RECONNECT_ATTEMPTS})`;
  }

  private cancelReconnectTimer(): void {
    if (this.reconnectTimer !== -1) {
      clearTimeout(this.reconnectTimer);
      this.reconnectTimer = -1;
    }
  }

  private resetReconnectState(): void {
    this.cancelReconnectTimer();
    this.reconnectAttempt = 0;
    this.isReconnecting = false;
    this.isHandlingTerminalSession = false;
  }

  private resetVideoSurface(): void {
    this.surfaceReady = false;
    this.surfaceId = '';
    this.renderVideoSurface = false;

    setTimeout(() => {
      if (!this.isPageActive || this.isExiting) {
        return;
      }
      this.renderVideoSurface = true;
    }, 50);
  }

  private applyStreamUnavailableStatus(status: string, resetSurface: boolean = true): void {
    this.showLoading = true;
    this.showControlPanel = false;
    this.resetManualUnlock();
    this.showPullFileBrowser = false;
    this.remoteBrowserRequestToken++;
    this.remoteDirectoryLoading = false;
    this.isTransferBusy = false;
    this.connectionStatus = status;
    this.clearAutoHideTimer();
    if (resetSurface) {
      this.resetVideoSurface();
    }
  }

  private isTransportDisconnectDetail(detail: string): boolean {
    const normalized = detail.toLowerCase();
    return normalized.includes('localsocketchannel: read failed') ||
      normalized.includes('localsocketchannel: peer closed') ||
      normalized.includes('tcpchannel: read failed') ||
      normalized.includes('tcpchannel: poll failed') ||
      normalized.includes('connection closed') ||
      normalized.includes('stream closed') ||
      normalized.includes('adb closed') ||
      normalized.includes('broken pipe') ||
      normalized.includes('server disconnected');
  }

  private buildSessionEndMessage(eventType: string, detail: string): string {
    if (eventType === 'disconnect' || this.isTransportDisconnectDetail(detail)) {
      return this.getResString($r('app.string.control_disconnected'));
    }
    return detail;
  }

  // 辅助方法：将 Resource 引用解析为字符串
  private getResString(res: Resource): string {
    try {
      const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
      return ctx.resourceManager.getStringSync(res.id);
    } catch (e) {
      return '';
    }
  }

  private getAbilityContext(): common.UIAbilityContext {
    return this.getUIContext().getHostContext() as common.UIAbilityContext;
  }

  private buildTransferProgressText(prefixRes: Resource, progress: number): string {
    return `${this.getResString(prefixRes)} ${progress}%`;
  }

  private async runTransferWithWatchdog<T>(
    transferFactory: (
      onProgress: (progress: number) => void,
      cancellationController: AdbTransferCancellationController
    ) => Promise<T>,
    onProgress: (progress: number) => void,
    cancellationController: AdbTransferCancellationController,
    timeoutMs: number = 60000
  ): Promise<T> {
    let timerId: number = -1;
    let settled = false;

    const clearTimer = (): void => {
      if (timerId !== -1) {
        clearTimeout(timerId);
        timerId = -1;
      }
    };

    const resetTimer = (reject: (reason?: Object) => void): void => {
      clearTimer();
      timerId = setTimeout(() => {
        if (settled) {
          return;
        }
        settled = true;
        timerId = -1;
        LoggerControlPage.warn('[ControlPage] Transfer watchdog timeout, cancelling dedicated ADB session');
        void cancellationController.cancel();
        reject(new Error('Transfer timeout or disconnected'));
      }, timeoutMs);
    };

    return await new Promise<T>((resolve, reject) => {
      const progressHandler = (progress: number): void => {
        if (settled) {
          return;
        }
        resetTimer(reject);
        onProgress(progress);
      };

      resetTimer(reject);

      const transferPromise: Promise<T> = transferFactory(progressHandler, cancellationController);
      void transferPromise.then((result: T) => {
        if (settled) {
          return;
        }
        settled = true;
        clearTimer();
        resolve(result);
      }).catch((err: Object) => {
        if (settled) {
          return;
        }
        settled = true;
        clearTimer();
        reject(err);
      });
    });
  }

  private async pushUriFile(
    uri: string,
    remotePath: string,
    onProgress?: (progress: number) => void,
    cancellationController?: AdbTransferCancellationController
  ): Promise<void> {
    const file = await fs.open(uri, fs.OpenMode.READ_ONLY);
    try {
      const stat = fs.statSync(uri);
      const fileSize = Number(stat.size);
      if (!Number.isFinite(fileSize) || fileSize <= 0) {
        throw new Error('Invalid file size');
      }

      if (!this.device) {
        throw new Error('No active device');
      }
      await AdbTransferService.pushFileFromFd(
        this.getAbilityContext(),
        this.device,
        file.fd,
        fileSize,
        remotePath,
        onProgress,
        cancellationController
      );
    } finally {
      await fs.close(file.fd);
    }
  }

  private async installPackageFromUri(
    uri: string,
    remoteName: string,
    installArgs: string,
    onProgress?: (progress: number) => void,
    cancellationController?: AdbTransferCancellationController
  ): Promise<libscrcpy.AdbInstallPackageResult> {
    const file = await fs.open(uri, fs.OpenMode.READ_ONLY);
    try {
      const stat = fs.statSync(uri);
      const fileSize = Number(stat.size);
      if (!Number.isFinite(fileSize) || fileSize <= 0) {
        throw new Error('Invalid file size');
      }

      if (!this.device) {
        throw new Error('No active device');
      }
      return await AdbTransferService.installPackageFromFd(
        this.getAbilityContext(),
        this.device,
        file.fd,
        fileSize,
        remoteName,
        installArgs,
        onProgress,
        cancellationController
      );
    } finally {
      await fs.close(file.fd);
    }
  }

  aboutToAppear() {
    this.isPageActive = true;
    this.isExiting = false;
    this.hasRestoredWindow = false;
    this.lastDisconnectWasUserInitiated = false;
    this.isInitializingClient = false;
    this.isStartingSession = false;
    this.resetReconnectState();
    try {
      const params = this.getUIContext().getRouter().getState().params as Record<string, Object>;
      if (params && typeof params['homeDisplayOrientation'] === 'number') {
        this.homeDisplayOrientation = params['homeDisplayOrientation'] as display.Orientation;
        LoggerControlPage.info(
          `[ControlPage] router homeDisplayOrientation=${this.homeDisplayOrientation} (${this.describeDisplayOrientation(this.homeDisplayOrientation)})`
        );
      } else {
        try {
          this.homeDisplayOrientation = display.getDefaultDisplaySync().orientation;
          LoggerControlPage.info(
            `[ControlPage] fallback capture homeDisplayOrientation=${this.homeDisplayOrientation} (${this.describeDisplayOrientation(this.homeDisplayOrientation)})`
          );
        } catch (err) {
          LoggerControlPage.error('Capture fallback display orientation failed:', err);
        }
      }
      if (params && params['device']) {
        this.device = params['device'] as Device;

        // 检查是否是从 Index 页面预连接后跳转的
        if (params['clientReady'] === true) {
          ClientSessionManager.getInstance().stopAll();
          // 客户端已连接，从缓存获取
          this.context = this.getUIContext().getHostContext() as common.UIAbilityContext;
          // Note: Index already started connecting, so we might want to sync state if possible
          // But for now, just show "Connecting..."
          this.updateConnectionStatus(this.getResString($r('app.string.connecting_status')));
          this.initFromExistingClient();
        } else {
          try {
            this.getUIContext().getPromptAction().showToast({ message: $r('app.string.init_control_page_error') });
          } catch (e) {
            LoggerControlPage.error('Show toast failed:', e);
          }
          setTimeout(() => {
            this.exitPage();
          }, 1000);
        }
      }
    } catch (e) {
      LoggerControlPage.error('Failed to get router params:', e);
      try {
        this.getUIContext().getPromptAction().showToast({ message: $r('app.string.init_control_page_error') });
      } catch (e) {
        LoggerControlPage.error('Show toast failed:', e);
      }
      setTimeout(() => {
        this.exitPage();
      }, 1000);
    }

    // 设置全屏并隐藏导航条
    this.setFullScreen();
    setTimeout((): void => {
      this.openRequestedTransferCenter();
    }, 0);
  }

  private onTransferCenterOpenRequestChange(): void {
    if (!this.transferCenterOpenRequested) return;
    setTimeout((): void => {
      this.openRequestedTransferCenter();
    }, 100);
  }

  private openRequestedTransferCenter(): void {
    if (!this.transferCenterOpenRequested) return;
    try {
      if (this.getUIContext().getRouter().getState().path !== 'pages/ControlPage') return;
    } catch (_error) {
      return;
    }
    AppStorage.setOrCreate<boolean>(TRANSFER_CENTER_OPEN_REQUEST_KEY, false);
    this.showTransferCenterSheet = true;
  }

  onPageHide(): void {
    this.closeManualUnlockDialog();
  }
  
  aboutToDisappear() {
    LoggerControlPage.info(
      `[ControlPage] aboutToDisappear isExiting=${this.isExiting} isConnected=${this.isConnected} sessionActive=${ClientSessionManager.getInstance().hasActiveSession()}`
    );
    this.isPageActive = false;
    this.lastDisconnectWasUserInitiated = true;
    this.cancelReconnectTimer();

    // 停止自动隐藏定时器
    if (this.autoHideTimer !== -1) {
      clearTimeout(this.autoHideTimer);
      this.autoHideTimer = -1;
    }

    // 关闭 Native Client (使用 SessionManager 统一管理)
    this.stopCurrentSession('aboutToDisappear');

    // 非主动退出路径才在这里兜底恢复，避免 exitPage() 与 aboutToDisappear() 双重恢复。
    if (!this.isExiting && !this.hasRestoredWindow) {
      this.restoreWindow();
    }
  }
  
  async restoreWindow() {
    if (this.hasRestoredWindow) {
      LoggerControlPage.info('[ControlPage] restoreWindow skipped because hasRestoredWindow=true');
      return;
    }
    try {
      const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
      const windowClass = await window.getLastWindow(ctx);
      let currentDisplayOrientation: display.Orientation | undefined = undefined;
      try {
        currentDisplayOrientation = display.getDefaultDisplaySync().orientation;
      } catch (err) {
        LoggerControlPage.error('Read current display orientation before restore failed:', err);
      }
      await windowClass.setWindowKeepScreenOn(false);
      // 恢复状态栏和导航栏
      await windowClass.setWindowSystemBarEnable(['status', 'navigation']);
      // 保持全屏布局，避免跳动，因为主页也是全屏布局
      await windowClass.setWindowLayoutFullScreen(true);
      // 先恢复进入远控前的实际方向，之后继续跟随系统自动旋转设置。
      let homeOrientation = window.Orientation.AUTO_ROTATION_RESTRICTED;
      switch (this.homeDisplayOrientation) {
        case display.Orientation.PORTRAIT:
          homeOrientation = window.Orientation.USER_ROTATION_PORTRAIT;
          break;
        case display.Orientation.LANDSCAPE:
          homeOrientation = window.Orientation.USER_ROTATION_LANDSCAPE_INVERTED;
          break;
        case display.Orientation.PORTRAIT_INVERTED:
          homeOrientation = window.Orientation.USER_ROTATION_PORTRAIT_INVERTED;
          break;
        case display.Orientation.LANDSCAPE_INVERTED:
          homeOrientation = window.Orientation.USER_ROTATION_LANDSCAPE;
          break;
        default:
          break;
      }
      LoggerControlPage.info(
        `[ControlPage] restoreWindow capturedHome=${this.homeDisplayOrientation} (${this.describeDisplayOrientation(this.homeDisplayOrientation)}) currentDisplay=${currentDisplayOrientation} (${this.describeDisplayOrientation(currentDisplayOrientation)}) targetWindowOrientation=${homeOrientation} (${this.describeWindowOrientation(homeOrientation)})`
      );
      await windowClass.setPreferredOrientation(homeOrientation);
      this.hasRestoredWindow = true;
      LoggerControlPage.info(
        `[ControlPage] restoreWindow applied targetWindowOrientation=${homeOrientation} (${this.describeWindowOrientation(homeOrientation)})`
      );
      this.appliedAutoOrientation = '';
      this.isLandscape = false;
    } catch (err) {
      LoggerControlPage.error('Restore window failed:', err);
    }
  }

  private async setWindowKeepScreenOn(enabled: boolean): Promise<void> {
    if (enabled && !this.device?.keepScreenOnWhileConnected) {
      return;
    }

    try {
      const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
      const windowClass = await window.getLastWindow(ctx);
      await windowClass.setWindowKeepScreenOn(enabled);
    } catch (err) {
      LoggerControlPage.error('Set window keep-screen-on failed:', err);
    }
  }

  // 追踪是否正在退出，防止多重调用
  private isExiting: boolean = false;
  private isPageActive: boolean = false;

  private stopCurrentSession(reason: string): void {
    const previousClient = this.nativeClient;
    this.nativeClient = undefined;
    this.resetManualUnlock();
    this.isConnected = false;
    this.isStarted = false;
    this.isStartingSession = false;
    this.stopStepTimer();
    this.shutdownKeyboardHandling();

    if (!previousClient) {
      return;
    }
    try {
      ClientSessionManager.getInstance().stop(previousClient);
    } catch (err) {
      LoggerControlPage.error(`[ControlPage] stopCurrentSession failed reason=${reason}:`, err);
      previousClient.stop();
    }
  }

  onBackPress(): boolean {
    if (this.showAdbConsole) {
      if (this.adbConsoleManageMode) {
        this.adbConsoleManageMode = false;
      } else {
        this.showAdbConsole = false;
      }
      return true;
    }
    if (this.showTransferCenterSheet) {
      this.showTransferCenterSheet = false;
      return true;
    }
    if (this.showPullFileBrowser) {
      this.closePullFileBrowser();
      return true;
    }
    if (this.showControlPanel) {
      this.collapseControlPanel();
      return true;
    }
    if (!this.nativeClient || !this.isConnected) {
      void this.exitPage();
      return true;
    }
    this.sendKeyToWorker(KeyCode.KEYCODE_BACK);
    return true;
  }

  // 统一退出页面逻辑
  async exitPage() {
    if (this.isExiting) {
      LoggerControlPage.info('[ControlPage] exitPage ignored because isExiting=true');
      return;
    }
    LoggerControlPage.info(
      `[ControlPage] exitPage start capturedHome=${this.homeDisplayOrientation} (${this.describeDisplayOrientation(this.homeDisplayOrientation)})`
    );
    this.isExiting = true;
    this.lastDisconnectWasUserInitiated = true;
    this.cancelReconnectTimer();
    this.isReconnecting = false;
    this.stopCurrentSession('exitPage');
    // 窗口恢复可能触发系统侧耗时，主动退出时不阻塞页面返回。
    void this.restoreWindow();

    try {
      const router = this.getUIContext().getRouter();
      const length = router.getLength(); // 返回页面栈数量
      const lenNum = typeof length === 'string' ? parseInt(length) : Number(length);

      if (lenNum > 1) {
        router.back();
      } else {
        router.replaceUrl({ url: 'pages/Index' });
      }
    } catch (e) {
      LoggerControlPage.error('Router back failed:', e);
      // 尝试强制跳转首页
      try {
        this.getUIContext().getRouter().replaceUrl({ url: 'pages/Index' });
      } catch (err) {
        LoggerControlPage.error('Force replace Index failed:', err);
      }
    }
  }
  
  // 发送按键事件到 Native
  private sendKeyToWorker(keyCode: KeyCode): void {
    if (!this.nativeClient || !this.isConnected) return;
    const packets = ControlPacket.createKeyEventPair(keyCode);
    packets.forEach(p => this.nativeClient!.sendControl(p));
  }

  private sendSingleControlPacket(packet: ArrayBuffer): void {
    if (!this.nativeClient || !this.isConnected) return;
    this.nativeClient.sendControl(packet);
  }

  private expandNotificationPanel(): void {
    this.sendSingleControlPacket(ControlPacket.createExpandNotificationPanel());
  }

  private expandSettingsPanel(): void {
    this.sendSingleControlPacket(ControlPacket.createExpandSettingsPanel());
  }

  private async syncKeyboardUhidAvailability(client: NativeStreamClient): Promise<void> {
    if (this.isKeyboardAvailabilitySyncing) {
      this.keyboardAvailabilityResyncRequested = true;
      this.keyboardSyncToken++;
      return;
    }

    this.isKeyboardAvailabilitySyncing = true;
    try {
      do {
        this.keyboardAvailabilityResyncRequested = false;
        const token = ++this.keyboardSyncToken;
        if (!this.device) {
          return;
        }

        const shouldEnable = this.device.forcePhysicalKeyboard || await this.hasPhysicalAlphabeticKeyboard();
        if (this.nativeClient !== client || !this.isConnected || !this.isPageActive || token !== this.keyboardSyncToken) {
          continue;
        }

        if (shouldEnable) {
          await this.initKeyboardUhidForSession(client, token);
        } else {
          this.releaseKeyboardUhid();
        }
      } while (this.keyboardAvailabilityResyncRequested && this.nativeClient === client && this.isConnected && this.isPageActive);
    } finally {
      this.isKeyboardAvailabilitySyncing = false;
      if (this.keyboardAvailabilityResyncRequested) {
        const currentClient = this.nativeClient;
        if (currentClient && this.isConnected && this.isPageActive) {
          void this.syncKeyboardUhidAvailability(currentClient);
        }
      }
    }
  }

  private async hasPhysicalAlphabeticKeyboard(): Promise<boolean> {
    try {
      const deviceIds = await inputDevice.getDeviceList();
      const detectedKeyboardIds: Set<number> = new Set<number>();
      for (const deviceId of deviceIds) {
        try {
          const keyboardType = await inputDevice.getKeyboardType(deviceId);
          if (keyboardType === inputDevice.KeyboardType.ALPHABETIC_KEYBOARD) {
            detectedKeyboardIds.add(deviceId);
          }
        } catch (err) {
          LoggerControlPage.warn('[ControlPage] Get keyboard type failed:', `deviceId=${deviceId}`, err);
        }
      }
      this.physicalAlphabeticKeyboardIds = detectedKeyboardIds;
      return detectedKeyboardIds.size > 0;
    } catch (err) {
      LoggerControlPage.warn('[ControlPage] Get input device list failed:', err);
    }
    this.physicalAlphabeticKeyboardIds.clear();
    return false;
  }

  private ensureInputDeviceChangeListener(): void {
    if (this.inputDeviceChangeListener) {
      return;
    }

    this.inputDeviceChangeListener = (data: inputDevice.DeviceListener) => {
      const client = this.nativeClient;
      if (!client || !this.isConnected || !this.isPageActive || this.device?.forcePhysicalKeyboard) {
        return;
      }
      if (data.type === 'remove' && this.physicalAlphabeticKeyboardIds.has(data.deviceId)) {
        this.physicalAlphabeticKeyboardIds.delete(data.deviceId);
        if (this.physicalAlphabeticKeyboardIds.size === 0) {
          this.keyboardSyncToken++;
          this.releaseKeyboardUhid();
        }
      }
      void this.syncKeyboardUhidAvailability(client);
    };

    try {
      inputDevice.on('change', this.inputDeviceChangeListener);
    } catch (err) {
      LoggerControlPage.warn('[ControlPage] Register input device listener failed:', err);
      this.inputDeviceChangeListener = undefined;
    }
  }

  private removeInputDeviceChangeListener(): void {
    if (!this.inputDeviceChangeListener) {
      return;
    }

    try {
      inputDevice.off('change', this.inputDeviceChangeListener);
    } catch (err) {
      LoggerControlPage.warn('[ControlPage] Unregister input device listener failed:', err);
    }
    this.inputDeviceChangeListener = undefined;
  }

  private async initKeyboardUhidForSession(client: NativeStreamClient, syncToken?: number): Promise<void> {
    if (this.isKeyboardUhidInitializing || this.keyboardUhid?.isCreated()) {
      return;
    }

    this.isKeyboardUhidInitializing = true;
    try {
      const available = await this.checkUhidAvailable(client);
      if (this.nativeClient !== client || !this.isConnected || !this.isPageActive ||
        (syncToken !== undefined && syncToken !== this.keyboardSyncToken)) {
        return;
      }

      if (!available) {
        LoggerControlPage.warn('[ControlPage] UHID keyboard unavailable on controlled device');
        return;
      }

      const keyboard = new KeyboardUhidController((data: ArrayBuffer): boolean => {
        if (this.nativeClient !== client || !this.isConnected) {
          return false;
        }
        return client.sendControl(data);
      });

      if (!keyboard.create()) {
        LoggerControlPage.warn('[ControlPage] UHID keyboard create packet was not accepted');
        return;
      }

      this.keyboardUhid = keyboard;
      this.requestKeyboardFocus();
      LoggerControlPage.info('[ControlPage] UHID keyboard enabled');
    } catch (err) {
      LoggerControlPage.warn('[ControlPage] Init UHID keyboard failed:', err);
    } finally {
      this.isKeyboardUhidInitializing = false;
    }
  }

  private async checkUhidAvailable(client: NativeStreamClient): Promise<boolean> {
    try {
      const result = await client.execShell('test -r /dev/uhid && test -w /dev/uhid && echo ok || echo no');
      const output = `${result.stdout}\n${result.stderr}`.toLowerCase();
      return output.includes('ok');
    } catch (err) {
      LoggerControlPage.warn('[ControlPage] UHID availability check failed:', err);
      return false;
    }
  }

  private releaseKeyboardUhid(): void {
    try {
      this.keyboardUhid?.destroy();
    } catch (err) {
      LoggerControlPage.warn('[ControlPage] Release UHID keyboard failed:', err);
    }
    this.keyboardUhid = undefined;
    this.isKeyboardUhidInitializing = false;
  }

  private shutdownKeyboardHandling(): void {
    this.removeInputDeviceChangeListener();
    this.keyboardSyncToken++;
    this.keyboardAvailabilityResyncRequested = false;
    this.releaseKeyboardUhid();
  }

  private requestKeyboardFocus(): void {
    setTimeout(() => {
      if (!this.isPageActive || this.showAdbConsole || this.manualUnlockDialog) {
        return;
      }
      try {
        this.getUIContext().getFocusController().requestFocus(this.KEYBOARD_FOCUS_ID);
      } catch (err) {
        LoggerControlPage.warn('[ControlPage] Request keyboard focus failed:', err);
      }
    }, 0);
  }

  private handleKeyboardEvent(event: KeyEvent): boolean {
    if (!this.isConnected || this.showPullFileBrowser || this.showAdbConsole || this.manualUnlockDialog ||
      !this.keyboardUhid?.isCreated()) {
      return false;
    }
    if (event.type !== KeyType.Down && event.type !== KeyType.Up) {
      return false;
    }
    return this.keyboardUhid.handleKeyCode(event.keyCode, event.type === KeyType.Down);
  }

  private shouldScheduleReconnect(): boolean {
    return !!this.device?.autoReconnect &&
      this.isPageActive &&
      !this.isExiting &&
      !this.lastDisconnectWasUserInitiated &&
      (this.hasReceivedFirstFrame || this.isReconnecting) &&
      this.reconnectAttempt < this.MAX_RECONNECT_ATTEMPTS;
  }

  private scheduleReconnect(reason: string): void {
    const nextAttempt = this.reconnectAttempt + 1;
    if (nextAttempt > this.MAX_RECONNECT_ATTEMPTS) {
      this.finishReconnectFailed(reason);
      return;
    }

    this.isHandlingTerminalSession = true;
    this.cancelReconnectTimer();
    this.reconnectAttempt = nextAttempt;
    this.isReconnecting = true;
    this.isConnected = false;
    this.isStarted = false;
    this.isStartingSession = false;
    this.hasReceivedFirstFrame = false;
    this.showLoading = true;
    this.updateConnectionStatus(this.buildReconnectStatus());
    this.applyStreamUnavailableStatus(this.buildReconnectStatus(), false);

    LoggerControlPage.warn(`[ControlPage] Scheduling reconnect ${this.reconnectAttempt}/${this.MAX_RECONNECT_ATTEMPTS}:`, reason);
    this.shutdownKeyboardHandling();
    void this.setWindowKeepScreenOn(false);

    const previousClient = this.nativeClient;
    this.nativeClient = undefined;
    try {
      ClientSessionManager.getInstance().stopAll();
    } catch (err) {
      LoggerControlPage.error('Stop client before reconnect failed:', err);
      previousClient?.stop();
    }
    this.resetVideoSurface();

    const delayMs = this.RECONNECT_DELAYS_MS[this.reconnectAttempt - 1] ??
      this.RECONNECT_DELAYS_MS[this.RECONNECT_DELAYS_MS.length - 1];
    this.reconnectTimer = setTimeout(() => {
      this.reconnectTimer = -1;
      if (!this.isPageActive || this.isExiting || this.lastDisconnectWasUserInitiated) {
        return;
      }
      this.initNativeClient();
      if (!this.nativeClient) {
        this.finishReconnectFailed('Native client unavailable');
        return;
      }
      this.isHandlingTerminalSession = false;
      this.startNativeSession();
    }, delayMs) as number;
  }

  private finishReconnectFailed(reason: string): void {
    this.cancelReconnectTimer();
    this.isReconnecting = false;
    this.isHandlingTerminalSession = true;
    this.isConnected = false;
    this.isStarted = false;
    this.stopStepTimer();
    this.connectionStatus = this.getResString($r('app.string.reconnect_failed'));
    LoggerControlPage.error('[ControlPage] Reconnect failed:', reason);

    try {
      this.getUIContext().getPromptAction().showToast({
        message: `${this.getResString($r('app.string.reconnect_failed'))}: ${reason}`
      });
    } catch (err) {
      LoggerControlPage.error('Show reconnect failed toast failed:', err);
    }

    setTimeout(() => {
      this.exitPage();
    }, 1500);
  }

  private handleClientEnded(client: NativeStreamClient, eventType: string, detail: string): void {
    if (this.nativeClient !== client) {
      return;
    }
    if (this.isHandlingTerminalSession) {
      return;
    }
    if (!this.isPageActive || this.isExiting || this.lastDisconnectWasUserInitiated) {
      LoggerControlPage.info('[ControlPage] Session end ignored:', `${eventType}: ${detail}`);
      return;
    }

    this.isHandlingTerminalSession = true;
    this.stopStepTimer();
    LoggerControlPage.warn('[ControlPage] Client session ended:', `${eventType}: ${detail}`);
    this.shutdownKeyboardHandling();
    this.isConnected = false;
    void this.setWindowKeepScreenOn(false);

    if (this.shouldScheduleReconnect()) {
      this.scheduleReconnect(detail);
      return;
    }

    this.isReconnecting = false;
    const message = this.buildSessionEndMessage(eventType, detail);
    const previousClient = this.nativeClient;
    this.nativeClient = undefined;
    try {
      ClientSessionManager.getInstance().stopAll();
    } catch (err) {
      LoggerControlPage.error('Stop client after terminal session failed:', err);
      previousClient?.stop();
    }
    this.applyStreamUnavailableStatus(message);
    this.connectionStatus = message;
    try {
      this.getUIContext().getPromptAction().showToast({ message });
    } catch (err) {
      LoggerControlPage.error('Show session end toast failed:', err);
    }
    setTimeout(() => {
      this.exitPage();
    }, 1500);
  }

  private shouldSuppressPendingStartError(rawMessage: string): boolean {
    if (!this.isPageActive || this.isExiting || this.lastDisconnectWasUserInitiated) {
      return true;
    }

    const normalized = rawMessage.trim().toLowerCase();
    return normalized === 'session stopped' ||
      normalized === 'failed to open stream' ||
      normalized.includes('reverse disconnected before ready');
  }

  private handleReconnectStartFailure(reason: string): boolean {
    if (!this.isReconnecting) {
      return false;
    }

    LoggerControlPage.warn(`[ControlPage] Reconnect attempt ${this.reconnectAttempt} failed:`, reason);
    this.isConnected = false;
    this.isStarted = false;
    this.isStartingSession = false;
    this.shutdownKeyboardHandling();

    const previousClient = this.nativeClient;
    this.nativeClient = undefined;
    try {
      ClientSessionManager.getInstance().stopAll();
    } catch (err) {
      LoggerControlPage.error('Stop failed reconnect client failed:', err);
      previousClient?.stop();
    }

    if (this.shouldScheduleReconnect()) {
      this.scheduleReconnect(reason);
    } else {
      this.finishReconnectFailed(reason);
    }
    return true;
  }

  // 从已连接的客户端初始化（Native 架构）
  private async initFromExistingClient(): Promise<void> {
    if (!this.device || !this.context) return;
    if (this.isInitializingClient) {
      return;
    }
    if (this.nativeClient && this.serverJarData) {
      this.startNativeSession();
      return;
    }

    this.isInitializingClient = true;
    try {
      // 1. 预加载 server.jar
      this.serverJarData = await ServerManager.loadServerFromRawfile(this.context);
      this.remoteLockStateJarData = await ServerManager.loadRemoteLockStateFromRawfile(this.context);

      // 2. 初始化 Native Client
      this.initNativeClient();

      // 3. 尝试启动会话 (如果 Surface 还没准备好，会在 onLoad 中再次调用)
      this.startNativeSession();

    } catch (err) {
      const errMsg = err instanceof Error ? err.message : String(err);
      LoggerControlPage.error('ControlPage: Init failed:', errMsg);
      if (this.shouldSuppressPendingStartError(errMsg)) {
        LoggerControlPage.info('[ControlPage] Init failure suppressed during page exit:', errMsg);
        return;
      }
      try {
        this.getUIContext().getPromptAction().showToast({ message: $r('app.string.init_control_page_error') });
      } catch (e) {
        LoggerControlPage.error('Show toast failed:', e);
      }
      setTimeout(() => {
        this.exitPage();
      }, 1500);
    } finally {
      this.isInitializingClient = false;
    }
  }

  // 初始化 Native Client 并设置监听器
  private initNativeClient(): void {
    if (!this.context || !this.device) return;
    if (this.nativeClient) {
      return;
    }

    const client = new NativeStreamClient(this.context, this.device, {
      onVideoConfig: (width: number, height: number) => {
        if (this.nativeClient !== client) {
          return;
        }
        this.videoWidth = width;
        this.videoHeight = height;
        this.calcVideoDisplaySize();
        void this.applyAutoSwitchOrientation();
      },
      onDisconnect: (reason: string) => {
        this.handleClientEnded(client, 'disconnect', reason);
      },
      onError: (error: string) => {
        this.handleClientEnded(client, 'error', error);
      },
      onClipboard: (text: string) => {
        if (this.nativeClient !== client) {
          return;
        }
        this.syncClipboardToSystem(text);
      },
      onUhidOutput: (data: string) => {
        if (this.nativeClient !== client) {
          return;
        }
        this.keyboardUhid?.handleUhidOutput(data);
      },
      onAdbReady: () => {
        if (!this.isUnlockSessionActive(client)) {
          return;
        }
        if (this.device?.lockScreenPassword?.trim()) {
          void this.tryAutoUnlock(client);
        } else {
          void this.detectManualUnlock(client);
        }
      },
      onFirstFrame: () => {
        if (this.nativeClient !== client) {
          return;
        }
        this.hasReceivedFirstFrame = true;
        this.reconnectAttempt = 0;
        this.isReconnecting = false;
        this.isHandlingTerminalSession = false;
        this.applyConnectedStatus();
        this.requestKeyboardFocus();
      },
      onWaitAuth: () => {
        if (this.nativeClient !== client) {
          return;
        }
        this.updateConnectionStatus(this.getResString($r('app.string.adb_auth_waiting')));
        try {
             this.getUIContext().getPromptAction().showToast({ message: $r('app.string.auth_required_toast') });
        } catch (e) {
          LoggerControlPage.error('Show toast failed:', e);
        }
      }
    });

    this.nativeClient = client;
    // 注册到 SessionManager
    ClientSessionManager.getInstance().register(this.nativeClient);
  }

  private isUnlockSessionActive(client: NativeStreamClient): boolean {
    return this.nativeClient === client && this.isPageActive &&
      !this.isExiting && !this.isHandlingTerminalSession && client.isSessionActive();
  }

  private isManualUnlockSessionActive(client: NativeStreamClient): boolean {
    return this.manualUnlockClient === client && this.isUnlockSessionActive(client);
  }

  private async detectManualUnlock(client: NativeStreamClient): Promise<void> {
    const probeData = this.remoteLockStateJarData;
    if (!probeData || probeData.byteLength === 0 || this.manualUnlockClient === client) {
      return;
    }
    this.manualUnlockClient = client;
    try {
      const state = await RemoteUnlockHelper.detectLockState(client, probeData,
        (): boolean => this.isManualUnlockSessionActive(client));
      if (state === RemoteLockState.LOCKED && this.isManualUnlockSessionActive(client)) {
        this.showManualUnlockPrompt = true;
        this.startManualUnlockPromptTimer();
      }
    } catch (err) {
      if (this.isManualUnlockSessionActive(client)) {
        LoggerControlPage.warn('[RemoteUnlock] Could not detect lock state for manual unlock:', err);
      }
    }
  }

  private startManualUnlockPromptTimer(): void {
    this.clearManualUnlockPromptTimer();
    this.manualUnlockPromptTimer = setTimeout((): void => {
      this.manualUnlockPromptTimer = -1;
      this.showManualUnlockPrompt = false;
    }, this.MANUAL_UNLOCK_PROMPT_TIMEOUT_MS);
  }

  private clearManualUnlockPromptTimer(): void {
    if (this.manualUnlockPromptTimer !== -1) {
      clearTimeout(this.manualUnlockPromptTimer);
      this.manualUnlockPromptTimer = -1;
    }
  }

  private dismissManualUnlockPrompt(): void {
    this.clearManualUnlockPromptTimer();
    this.showManualUnlockPrompt = false;
  }

  private openManualUnlockDialog(): void {
    const client = this.manualUnlockClient;
    if (!client || !this.showManualUnlockPrompt || !this.isManualUnlockSessionActive(client) ||
      this.manualUnlockInFlight || this.manualUnlockDialog) {
      return;
    }
    this.clearManualUnlockPromptTimer();
    this.manualUnlockDialog = new CustomDialogController({
      builder: RemoteUnlockPasswordDialog({
        onConfirm: (password: string): void => {
          if (this.manualUnlockDialog !== dialog) {
            return;
          }
          void this.submitManualUnlock(client, password);
          this.closeManualUnlockDialog();
        }
      }),
      alignment: DialogAlignment.Center,
      autoCancel: true,
      customStyle: true,
      onDidDisappear: (): void => {
        if (this.manualUnlockDialog === dialog) {
          this.manualUnlockDialog = undefined;
          if (this.showManualUnlockPrompt && !this.manualUnlockInFlight && this.isManualUnlockSessionActive(client)) {
            this.startManualUnlockPromptTimer();
          }
        }
      }
    });
    const dialog = this.manualUnlockDialog;
    dialog.open();
  }

  private closeManualUnlockDialog(): void {
    const dialog = this.manualUnlockDialog;
    this.manualUnlockDialog = undefined;
    dialog?.close();
  }

  private resetManualUnlock(): void {
    this.manualUnlockClient = undefined;
    this.reopenManualUnlockPasswordScreen = false;
    this.dismissManualUnlockPrompt();
    this.manualUnlockInFlight = false;
    this.closeManualUnlockDialog();
  }

  private async submitManualUnlock(client: NativeStreamClient, password: string): Promise<void> {
    const probeData = this.remoteLockStateJarData;
    if (!probeData || !password.trim() || this.manualUnlockInFlight || !this.isManualUnlockSessionActive(client)) {
      return;
    }
    this.manualUnlockInFlight = true;
    const reopenPasswordScreen = this.reopenManualUnlockPasswordScreen;
    this.reopenManualUnlockPasswordScreen = false;
    try {
      const result = await RemoteUnlockHelper.tryUnlock(client, password, {
        probeData,
        reopenPasswordScreen,
        shouldContinue: (): boolean => this.isManualUnlockSessionActive(client)
      });
      if (!this.isManualUnlockSessionActive(client)) {
        return;
      }
      if (result.success) {
        this.dismissManualUnlockPrompt();
        return;
      }
      this.reopenManualUnlockPasswordScreen = result.credentialSubmitted &&
        result.finalState === RemoteLockState.LOCKED;
    } catch (_) {
      if (this.isManualUnlockSessionActive(client)) {
        LoggerControlPage.warn('[RemoteUnlock] Manual unlock failed');
      }
    } finally {
      if (this.manualUnlockClient === client) {
        this.manualUnlockInFlight = false;
      }
    }
    if (!this.isManualUnlockSessionActive(client)) {
      return;
    }
    if (this.showManualUnlockPrompt && !this.manualUnlockDialog) {
      this.startManualUnlockPromptTimer();
    }
    try {
      this.getUIContext().getPromptAction().showToast({ message: $r('app.string.remote_manual_unlock_failed') });
    } catch (err) {
      LoggerControlPage.warn('[RemoteUnlock] Could not show failure message:', err);
    }
  }

  private async tryAutoUnlock(client: NativeStreamClient): Promise<void> {
    const password = this.device?.lockScreenPassword ?? '';
    if (!password.trim() || !this.isUnlockSessionActive(client)) {
      return;
    }

    if (this.autoUnlockInFlight) {
      // A reconnect may finish ADB setup while the old client's lock
      // query is unwinding. Queue only the new client and never overlap two
      // credential flows for the same control page.
      if (this.activeAutoUnlockClient !== client) {
        this.pendingAutoUnlockClient = client;
      }
      return;
    }

    // A credential is submitted at most once for one native client. A new
    // client generation must run lock-state detection again instead of being
    // permanently blocked by an uncertain result from the previous client.
    if (this.credentialSubmittedAutoUnlockClient === client) {
      return;
    }
    this.credentialSubmittedAutoUnlockClient = undefined;

    this.autoUnlockInFlight = true;
    this.activeAutoUnlockClient = client;
    const unlockStartedAt = Date.now();
    try {
      const result = await RemoteUnlockHelper.tryUnlock(client, password, {
        onLockedDetected: () => {
          if (!this.isUnlockSessionActive(client)) {
            return;
          }
          try {
            this.getUIContext().getPromptAction().showToast({
              message: $r('app.string.remote_unlock_detected_toast')
            });
          } catch (error) {
            LoggerControlPage.warn('[RemoteUnlock] show detected-lock toast failed:', error);
          }
        },
        onCredentialSubmitted: () => {
          this.credentialSubmittedAutoUnlockClient = client;
        },
        shouldContinue: (): boolean => this.isUnlockSessionActive(client)
      });
      // A confirmed unlock makes a future reconnect safe to evaluate again.
      // Keep the guard only when submission failed or the final state is
      // uncertain, where retrying could duplicate input or increase lockouts.
      if (result.credentialSubmitted && result.success &&
        this.credentialSubmittedAutoUnlockClient === client) {
        this.credentialSubmittedAutoUnlockClient = undefined;
      }
      if (this.nativeClient !== client) {
        return;
      }
      LoggerControlPage.info(
        `[RemoteUnlock] completed attempted=${result.attempted} credentialSubmitted=${result.credentialSubmitted} ` +
        `success=${result.success} ` +
        `initialState=${result.initialState} finalState=${result.finalState} elapsedMs=${Date.now() - unlockStartedAt}`
      );
    } catch (error) {
      const message = error instanceof Error ? error.message : String(error);
      if (message === REMOTE_UNLOCK_CANCELLED_ERROR || message === 'Session stopped') {
        LoggerControlPage.info('[RemoteUnlock] cancelled because the session is no longer active');
      } else {
        LoggerControlPage.warn('[RemoteUnlock] failed:', message);
      }
    } finally {
      this.autoUnlockInFlight = false;
      this.activeAutoUnlockClient = undefined;
      const pendingClient = this.pendingAutoUnlockClient;
      this.pendingAutoUnlockClient = undefined;
      if (pendingClient && this.nativeClient === pendingClient && this.isPageActive && !this.isExiting) {
        void this.tryAutoUnlock(pendingClient);
      }
    }
  }

  // 尝试启动 Native 会话
  private async startNativeSession(): Promise<void> {
    if (this.isStarted || this.isStartingSession) {
      return;
    }
    if (!this.serverJarData || !this.surfaceReady || !this.surfaceId || !this.nativeClient) {
      return;
    }

    const client = this.nativeClient;
    this.isStarted = true;
    this.isStartingSession = true;
    this.hasReceivedFirstFrame = false;
    this.showLoading = true;
    try {
      this.updateConnectionStatus(this.isReconnecting
        ? this.buildReconnectStatus()
        : this.getResString($r('app.string.connecting_status'))); // "正在连接..."
      
      // 启动会话 (异步)
      await client.start(this.serverJarData, this.remoteLockStateJarData, this.surfaceId);
      if (this.nativeClient !== client || !this.isPageActive) {
        return;
      }
      
      this.isConnected = true;
      this.ensureInputDeviceChangeListener();
      void this.syncKeyboardUhidAvailability(client);
      this.requestKeyboardFocus();
      if (this.hasReceivedFirstFrame) {
        this.applyConnectedStatus();
      } else if (this.isReconnecting) {
        this.connectionStatus = this.buildReconnectStatus();
      } else {
        this.applyWaitingForFirstFrameStatus();
      }
      void this.setWindowKeepScreenOn(true);
    } catch (err) {
      if (this.nativeClient === client) {
        this.resetManualUnlock();
      }
      this.stopStepTimer(); // Stop timer on failure
      await this.setWindowKeepScreenOn(false);
      this.isStarted = false;
      let errMsg = err instanceof Error ? err.message : String(err);
      if (this.shouldSuppressPendingStartError(errMsg)) {
        LoggerControlPage.info('[ControlPage] Start failure suppressed during page exit:', errMsg);
        return;
      }
      
      // Check if it's a resource string key
      if (errMsg.startsWith('app.string.')) {
         try {
             if (errMsg === 'app.string.connect_timeout_toast') {
                 errMsg = this.getResString($r('app.string.connect_timeout_toast'));
             } else if (errMsg === 'app.string.adb_auth_failed') {
                 errMsg = this.getResString($r('app.string.adb_auth_failed'));
             } else if (errMsg === 'app.string.adb_native_connect_failed') {
                 errMsg = this.getResString($r('app.string.adb_native_connect_failed'));
             } else if (errMsg === 'app.string.adb_wireless_tls_failed') {
                 errMsg = this.getResString($r('app.string.adb_wireless_tls_failed'));
             } else if (errMsg === 'app.string.adb_wireless_tls_interrupted') {
                 errMsg = this.getResString($r('app.string.adb_wireless_tls_interrupted'));
             } else if (errMsg === 'app.string.adb_wireless_protocol_failed') {
                 errMsg = this.getResString($r('app.string.adb_wireless_protocol_failed'));
             } else if (errMsg === 'app.string.server_prepare_failed') {
                 errMsg = this.getResString($r('app.string.server_prepare_failed'));
             } else if (errMsg === 'app.string.adb_connect_timeout') {
                 errMsg = this.getResString($r('app.string.adb_connect_timeout'));
             } else if (errMsg === 'app.string.adb_auth_timeout') {
                 errMsg = this.getResString($r('app.string.adb_auth_timeout'));
              } else if (errMsg === 'app.string.adb_auth_disconnected') {
                  errMsg = this.getResString($r('app.string.adb_auth_disconnected'));
              } else if (errMsg === 'app.string.connection_cancelled') {
                  if (!this.isReconnecting) {
                    // User cancelled, do not show error
                    return;
                  }
                  errMsg = this.getResString($r('app.string.control_disconnected'));
              }
          } catch (e) {
              LoggerControlPage.error('Failed to resolve error resource', e);
          }
      }

      if (this.handleReconnectStartFailure(errMsg)) {
        return;
      }

      LoggerControlPage.error('[ControlPage] Start session failed:', errMsg);
      
      // Use Dialog instead of Toast for critical connection errors so the user has time to read it
      // before calculations/cleanup closes the page.
      if (this.isPageActive) {
        try {
            this.getUIContext().getPromptAction().showDialog({
                title: $r('app.string.error_title'), // "Error" / "提示"
                message: errMsg,
                buttons: [
                    {
                        text: $r('app.string.confirm'), // "Confirm" / "确定"
                        color: '#007DFF' // Standard Blue, works in both modes
                    }
                ],
                onDidDisappear: () => {
                    void this.exitPage();
                }
            }).catch((dialogError: Error) => {
                LoggerControlPage.error('Connection error dialog failed:', dialogError);
                void this.exitPage();
            });
        } catch (e) {
            // Fallback if dialog fails (shouldn't happen)
            this.getUIContext().getPromptAction().showToast({ message: errMsg });
            setTimeout(() => { this.exitPage(); }, 3000);
        }
      }
    } finally {
      this.isStartingSession = false;
    }
  }

  // 同步剪贴板到系统
  private async syncClipboardToSystem(text: string): Promise<void> {
    try {
      const systemPasteboard = pasteboard.getSystemPasteboard();
      const pasteData = pasteboard.createData(pasteboard.MIMETYPE_TEXT_PLAIN, text);
      await systemPasteboard.setData(pasteData);
      LoggerControlPage.debug('[ControlPage] Clipboard synced to system');
    } catch (err) {
      LoggerControlPage.error('[ControlPage] Failed to sync clipboard:', err);
    }
  }

  private async handleSendFile(): Promise<void> {
    if (!(await this.beginTransfer())) {
      return;
    }

    let fileName: string = this.getResString($r('app.string.send_file_start'));
    let taskId: string | undefined = undefined;
    let launchLockReleased: boolean = false;
    const cancellationController = new AdbTransferCancellationController();
    try {
      const uri = await this.pickDocument();
      if (!uri) {
        return;
      }

      fileName = this.getFileNameFromUri(uri);
      const targetDirectory = await this.openSendFileBrowser(this.buildDefaultTransferDirectoryPath());
      if (!targetDirectory) {
        return;
      }
      const remotePath = `${targetDirectory}${fileName}`;
      if (!this.device) {
        throw new Error('No active device');
      }
      taskId = await this.transferManager.createTask(this.getAbilityContext(), {
        type: TransferTaskType.SEND,
        device: this.device,
        fileName: fileName,
        preparingText: this.getResString($r('app.string.transfer_notification_preparing')),
        cancellationController: cancellationController
      });
      this.isTransferBusy = false;
      launchLockReleased = true;
      this.getUIContext().getPromptAction().showToast({ message: $r('app.string.send_file_start') });
      await this.runTransferWithWatchdog<void>((
        progressHandler: (progress: number) => void,
        controller: AdbTransferCancellationController
      ) => {
        return this.pushUriFile(uri, remotePath, progressHandler, controller);
      }, (progress: number) => {
        this.transferManager.updateProgress(
          taskId!,
          progress,
          this.buildTransferProgressText($r('app.string.transfer_notification_sending_prefix'), progress)
        );
      }, cancellationController);
      await this.transferManager.completeTask(
        taskId,
        `${this.getResString($r('app.string.transfer_notification_completed_prefix'))}${remotePath}`
      );
      this.getUIContext().getPromptAction().showToast({
        message: `${this.getResString($r('app.string.send_file_success_prefix'))}${remotePath}`
      });
    } catch (err) {
      const errMsg = err instanceof Error ? err.message : String(err);
      const friendlyMessage = this.resolveTransferErrorMessage(errMsg, 'send');
      LoggerControlPage.error('[ControlPage] Send file failed:', errMsg);
      if (taskId) {
        await this.transferManager.failTask(
          taskId,
          `${this.getResString($r('app.string.transfer_notification_failed_prefix'))}${friendlyMessage}`
        );
      }
      if (!cancellationController.isCancellationRequested()) {
        this.getUIContext().getPromptAction().showDialog({
          title: $r('app.string.error_title'),
          message: `${this.getResString($r('app.string.send_file_failed_prefix'))}${friendlyMessage}`,
          buttons: [{ text: $r('app.string.confirm'), color: '#007DFF' }]
        });
      }
    } finally {
      if (!launchLockReleased) {
        this.isTransferBusy = false;
      }
      this.startAutoHideTimer();
    }
  }

  private async openPullFileBrowser(): Promise<void> {
    if (!(await this.beginTransfer())) {
      return;
    }
    await this.openRemoteBrowser(this.REMOTE_BROWSER_MODE_PULL, this.buildDefaultTransferDirectoryPath());
  }

  private async openRemoteBrowser(mode: number, path: string): Promise<void> {
    this.remoteBrowserMode = mode;
    this.remoteDirectoryPath = normalizeRemoteDirectoryPath(path);
    this.showPullFileBrowser = true;
    await this.loadRemoteDirectory(this.remoteDirectoryPath);
  }

  private async openSendFileBrowser(defaultPath: string): Promise<string | undefined> {
    await this.openRemoteBrowser(this.REMOTE_BROWSER_MODE_SEND, defaultPath);
    return new Promise<string | undefined>((resolve) => {
      this.pendingRemoteDirectoryResolve = resolve;
    });
  }

  private closePullFileBrowser(): void {
    this.remoteBrowserRequestToken++;
    this.remoteDirectoryLoading = false;
    this.remoteDirectoryError = '';
    this.showPullFileBrowser = false;
    const resolver = this.pendingRemoteDirectoryResolve;
    this.pendingRemoteDirectoryResolve = undefined;
    if (resolver) {
      resolver(undefined);
    }
    this.isTransferBusy = false;
    this.startAutoHideTimer();
    this.requestKeyboardFocus();
  }

  private handlePullFileBrowserDisappear(): void {
    if (this.remoteBrowserHandingOff) {
      this.remoteBrowserHandingOff = false;
      return;
    }
    if (this.isTransferBusy) {
      this.closePullFileBrowser();
    }
  }

  private confirmSendFileTargetDirectory(): void {
    const selectedDirectory = normalizeRemoteDirectoryPath(this.remoteDirectoryPath);
    const resolver = this.pendingRemoteDirectoryResolve;
    this.pendingRemoteDirectoryResolve = undefined;
    this.remoteBrowserRequestToken++;
    this.remoteBrowserHandingOff = true;
    this.showPullFileBrowser = false;
    if (resolver) {
      resolver(selectedDirectory);
    }
  }

  private async loadRemoteDirectory(path: string): Promise<void> {
    const client = this.nativeClient;
    if (!client || !this.isConnected) {
      this.remoteDirectoryError = this.getResString($r('app.string.control_disconnected'));
      return;
    }

    const targetPath = normalizeRemoteDirectoryPath(path);
    const requestToken = ++this.remoteBrowserRequestToken;
    this.remoteDirectoryPath = targetPath;
    this.remoteDirectoryEntries = [];
    this.remoteDirectoryLoading = true;
    this.remoteDirectoryError = '';

    try {
      const entries = await client.listRemoteDirectory(targetPath);
      if (requestToken !== this.remoteBrowserRequestToken || !this.showPullFileBrowser) {
        return;
      }
      entries.sort(compareRemoteFileEntries);
      this.remoteDirectoryEntries = entries;
    } catch (err) {
      if (requestToken !== this.remoteBrowserRequestToken || !this.showPullFileBrowser) {
        return;
      }
      const detail = err instanceof Error ? err.message : String(err);
      LoggerControlPage.warn('[ControlPage] List remote directory failed:', detail);
      this.remoteDirectoryEntries = [];
      this.remoteDirectoryError = `${this.getResString($r('app.string.pull_file_browse_failed_prefix'))}${detail}`;
    } finally {
      if (requestToken === this.remoteBrowserRequestToken) {
        this.remoteDirectoryLoading = false;
      }
    }
  }

  private async handleRemoteEntryClick(entry: libscrcpy.RemoteFileEntry): Promise<void> {
    if (this.remoteDirectoryLoading) {
      return;
    }
    if (entry.isDirectory) {
      await this.loadRemoteDirectory(entry.path);
      return;
    }
    if (this.remoteBrowserMode === this.REMOTE_BROWSER_MODE_SEND) {
      this.getUIContext().getPromptAction().showToast({ message: $r('app.string.send_file_directory_only') });
      return;
    }
    if (!entry.isRegularFile) {
      this.getUIContext().getPromptAction().showToast({ message: $r('app.string.pull_file_unsupported_type') });
      return;
    }

    let destinationUri: string | undefined;
    try {
      destinationUri = await this.pickSaveDestination(entry.name);
    } catch (err) {
      const detail = err instanceof Error ? err.message : String(err);
      this.getUIContext().getPromptAction().showDialog({
        title: $r('app.string.error_title'),
        message: `${this.getResString($r('app.string.pull_file_save_picker_failed_prefix'))}${detail}`,
        buttons: [{ text: $r('app.string.confirm'), color: '#007DFF' }]
      });
      return;
    }
    if (!destinationUri) {
      return;
    }

    this.remoteBrowserRequestToken++;
    this.remoteBrowserHandingOff = true;
    this.showPullFileBrowser = false;
    await this.pullRemoteFile(entry, destinationUri);
  }

  private async pickSaveDestination(fileName: string): Promise<string | undefined> {
    const documentPicker = new picker.DocumentViewPicker();
    const options = new picker.DocumentSaveOptions();
    options.newFileNames = [fileName];
    try {
      const uris = await documentPicker.save(options);
      return uris && uris.length > 0 ? uris[0] : undefined;
    } catch (err) {
      const detail = err instanceof Error ? err.message : String(err);
      if (detail.toLowerCase().includes('cancel')) {
        return undefined;
      }
      throw new Error(detail);
    }
  }

  private async pullRemoteFile(entry: libscrcpy.RemoteFileEntry, destinationUri: string): Promise<void> {
    const fileName: string = entry.name;
    let destinationFile: fs.File | undefined;
    let taskId: string | undefined = undefined;
    let launchLockReleased: boolean = false;
    const cancellationController = new AdbTransferCancellationController();
    try {
      if (!this.device) {
        throw new Error('No active device');
      }
      destinationFile = await fs.open(
        destinationUri,
        fs.OpenMode.CREATE | fs.OpenMode.READ_WRITE | fs.OpenMode.TRUNC
      );
      taskId = await this.transferManager.createTask(this.getAbilityContext(), {
        type: TransferTaskType.PULL,
        device: this.device,
        fileName: fileName,
        preparingText: this.getResString($r('app.string.transfer_notification_preparing')),
        cancellationController: cancellationController
      });
      this.isTransferBusy = false;
      launchLockReleased = true;
      this.getUIContext().getPromptAction().showToast({ message: $r('app.string.pull_file_start') });
      await this.runTransferWithWatchdog<number>((
        progressHandler: (progress: number) => void,
        controller: AdbTransferCancellationController
      ) => {
        return AdbTransferService.pullFileToFd(
          this.getAbilityContext(),
          this.device!,
          destinationFile!.fd,
          entry.path,
          progressHandler,
          controller
        );
      }, (progress: number) => {
        this.transferManager.updateProgress(
          taskId!,
          progress,
          this.buildTransferProgressText($r('app.string.transfer_notification_downloading_prefix'), progress)
        );
      }, cancellationController);
      await this.transferManager.completeTask(
        taskId,
        this.getResString($r('app.string.pull_file_completed'))
      );
      this.getUIContext().getPromptAction().showToast({
        message: `${this.getResString($r('app.string.pull_file_success_prefix'))}${fileName}`
      });
    } catch (err) {
      const detail = err instanceof Error ? err.message : String(err);
      const friendlyMessage = this.resolveTransferErrorMessage(detail, 'pull');
      LoggerControlPage.error('[ControlPage] Pull file failed:', detail);
      if (taskId) {
        await this.transferManager.failTask(
          taskId,
          `${this.getResString($r('app.string.transfer_notification_failed_prefix'))}${friendlyMessage}`
        );
      }
      if (!cancellationController.isCancellationRequested()) {
        this.getUIContext().getPromptAction().showDialog({
          title: $r('app.string.error_title'),
          message: `${this.getResString($r('app.string.pull_file_failed_prefix'))}${friendlyMessage}`,
          buttons: [{ text: $r('app.string.confirm'), color: '#007DFF' }]
        });
      }
    } finally {
      if (destinationFile) {
        await fs.close(destinationFile.fd);
      }
      if (!launchLockReleased) {
        this.isTransferBusy = false;
      }
      this.startAutoHideTimer();
      this.requestKeyboardFocus();
    }
  }

  private formatRemoteFileSize(size: number): string {
    if (size < 1024) {
      return `${size} B`;
    }
    if (size < 1024 * 1024) {
      return `${(size / 1024).toFixed(1)} KB`;
    }
    if (size < 1024 * 1024 * 1024) {
      return `${(size / (1024 * 1024)).toFixed(1)} MB`;
    }
    return `${(size / (1024 * 1024 * 1024)).toFixed(1)} GB`;
  }

  private formatRemoteFileTime(timestampSeconds: number): string {
    if (timestampSeconds <= 0) {
      return '';
    }
    const date = new Date(timestampSeconds * 1000);
    const pad = (value: number): string => value < 10 ? `0${value}` : `${value}`;
    return `${date.getFullYear()}-${pad(date.getMonth() + 1)}-${pad(date.getDate())} ` +
      `${pad(date.getHours())}:${pad(date.getMinutes())}`;
  }

  private async handleInstallPackage(): Promise<void> {
    if (!(await this.beginTransfer())) {
      return;
    }

    let remoteName: string = this.getResString($r('app.string.install_app_start'));
    let taskId: string | undefined = undefined;
    let launchLockReleased: boolean = false;
    const cancellationController = new AdbTransferCancellationController();
    try {
      const uri = await this.pickDocument(['.apk']);
      if (!uri) {
        return;
      }

      remoteName = this.getFileNameFromUri(uri);
      if (!this.device) {
        throw new Error('No active device');
      }
      taskId = await this.transferManager.createTask(this.getAbilityContext(), {
        type: TransferTaskType.INSTALL,
        device: this.device,
        fileName: remoteName,
        preparingText: this.getResString($r('app.string.transfer_notification_preparing')),
        cancellationController: cancellationController
      });
      this.isTransferBusy = false;
      launchLockReleased = true;
      this.getUIContext().getPromptAction().showToast({ message: $r('app.string.install_app_start') });
      const result: libscrcpy.AdbInstallPackageResult = await this.runTransferWithWatchdog<libscrcpy.AdbInstallPackageResult>((
        progressHandler: (progress: number) => void,
        controller: AdbTransferCancellationController
      ) => {
        return this.installPackageFromUri(uri, remoteName, '-r', progressHandler, controller);
      }, (progress: number) => {
        const statusText = progress >= 95
          ? this.getResString($r('app.string.transfer_notification_installing'))
          : this.buildTransferProgressText($r('app.string.transfer_notification_uploading_prefix'), progress);
        this.transferManager.updateProgress(taskId!, progress, statusText);
      }, cancellationController);
      if (!result.success) {
        const installOutput: string = result.stderr.length > 0
          ? result.stderr
          : (result.stdout.length > 0 ? result.stdout : `exitCode=${result.exitCode}`);
        throw new Error(installOutput);
      }
      await this.transferManager.completeTask(
        taskId,
        this.getResString($r('app.string.transfer_notification_install_success'))
      );
      this.getUIContext().getPromptAction().showToast({ message: $r('app.string.install_app_success') });
    } catch (err) {
      const errMsg = err instanceof Error ? err.message : String(err);
      LoggerControlPage.error('[ControlPage] Install package failed:', errMsg);
      if (taskId) {
        await this.transferManager.failTask(
          taskId,
          `${this.getResString($r('app.string.transfer_notification_failed_prefix'))}${this.resolveInstallErrorMessage(errMsg)}`
        );
      }
      if (!cancellationController.isCancellationRequested()) {
        this.getUIContext().getPromptAction().showDialog({
          title: $r('app.string.error_title'),
          message: `${this.getResString($r('app.string.install_app_failed_prefix'))}${this.resolveInstallErrorMessage(errMsg)}`,
          buttons: [{ text: $r('app.string.confirm'), color: '#007DFF' }]
        });
      }
    } finally {
      if (!launchLockReleased) {
        this.isTransferBusy = false;
      }
      this.startAutoHideTimer();
    }
  }

  private async beginTransfer(): Promise<boolean> {
    if (this.isTransferBusy) {
      this.getUIContext().getPromptAction().showToast({ message: $r('app.string.transfer_busy') });
      return false;
    }
    if (!this.nativeClient || !this.isConnected || !this.nativeClient.isAdbReady()) {
      this.getUIContext().getPromptAction().showToast({ message: $r('app.string.control_disconnected') });
      return false;
    }
    if (!this.transferManager.canStartTransfer()) {
      this.getUIContext().getPromptAction().showToast({ message: $r('app.string.transfer_limit_reached') });
      return false;
    }
    this.isTransferBusy = true;
    this.showControlPanel = false;
    this.clearAutoHideTimer();
    return true;
  }

  private buildDefaultTransferDirectoryPath(): string {
    const configuredBasePath = this.device?.fileReceivePath?.trim() ?? '';
    const fallbackPath = '/sdcard/Download/';
    const basePath = configuredBasePath.length > 0 ? configuredBasePath : fallbackPath;
    return basePath.endsWith('/') ? basePath : `${basePath}/`;
  }

  private resolveInstallErrorMessage(rawMessage: string): string {
    const normalizedMessage = rawMessage.trim().toLowerCase();
    if (normalizedMessage.includes('reject adb install')) {
      return this.getResString($r('app.string.install_app_error_reject_adb'));
    }
    if (normalizedMessage.includes('install_failed_user_restricted')) {
      return this.getResString($r('app.string.install_app_error_user_restricted'));
    }
    if (normalizedMessage.includes('install_failed')) {
      return `${this.getResString($r('app.string.install_app_error_failed_prefix'))}${rawMessage}`;
    }
    return rawMessage;
  }

  private resolveTransferErrorMessage(rawMessage: string, action: 'send' | 'pull'): string {
    const normalizedMessage = rawMessage.trim().toLowerCase();

    if (normalizedMessage.includes('read-only file system')) {
      return action === 'send'
        ? this.getResString($r('app.string.send_file_error_read_only'))
        : this.getResString($r('app.string.pull_file_error_read_only'));
    }
    if (normalizedMessage.includes('permission denied') || normalizedMessage.includes('operation not permitted')) {
      return action === 'send'
        ? this.getResString($r('app.string.send_file_error_permission_denied'))
        : this.getResString($r('app.string.pull_file_error_permission_denied'));
    }
    if (normalizedMessage.includes('no such file or directory') || normalizedMessage.includes('does not exist')) {
      return action === 'send'
        ? this.getResString($r('app.string.send_file_error_path_not_found'))
        : this.getResString($r('app.string.pull_file_error_path_not_found'));
    }
    if (normalizedMessage.includes('unauthorized')
      || normalizedMessage.includes('authentication')
      || normalizedMessage.includes('auth required')) {
      return this.getResString($r('app.string.transfer_error_auth_required'));
    }
    if (normalizedMessage.includes('device offline')
      || normalizedMessage.includes('closed by remote')
      || normalizedMessage.includes('connection reset')
      || normalizedMessage.includes('broken pipe')
      || normalizedMessage.includes('channel closed')
      || normalizedMessage.includes('read failed')
      || normalizedMessage.includes('write failed')
      || normalizedMessage.includes('not connected')) {
      return this.getResString($r('app.string.transfer_error_connection_lost'));
    }
    if (normalizedMessage.includes('timeout') || normalizedMessage.includes('timed out')) {
      return this.getResString($r('app.string.transfer_error_timeout'));
    }

    return this.getResString($r('app.string.transfer_error_generic'));
  }

  private async pickDocument(fileSuffixFilters: Array<string> = []): Promise<string | undefined> {
    const documentPicker = new picker.DocumentViewPicker();
    const options = new picker.DocumentSelectOptions();
    options.maxSelectNumber = 1;
    if (fileSuffixFilters.length > 0) {
      options.fileSuffixFilters = fileSuffixFilters;
    }

    try {
      const uris = await documentPicker.select(options);
      if (!uris || uris.length === 0) {
        this.getUIContext().getPromptAction().showToast({ message: $r('app.string.file_pick_cancelled') });
        return undefined;
      }
      return uris[0];
    } catch (err) {
      const errMsg = err instanceof Error ? err.message : String(err);
      if (errMsg.toLowerCase().includes('cancel')) {
        return undefined;
      }
      throw new Error(errMsg);
    }
  }

  private async readFileToArrayBuffer(uri: string): Promise<ArrayBuffer> {
    const file = await fs.open(uri, fs.OpenMode.READ_ONLY);
    try {
      const stat = fs.statSync(uri);
      const fileSize = Number(stat.size);
      if (!Number.isFinite(fileSize) || fileSize <= 0) {
        throw new Error('Invalid file size');
      }

      const fileData = new ArrayBuffer(fileSize);
      const bytesRead = fs.readSync(file.fd, fileData);
      if (bytesRead <= 0) {
        throw new Error('Failed to read file');
      }
      return bytesRead === fileSize ? fileData : fileData.slice(0, bytesRead);
    } finally {
      await fs.close(file.fd);
    }
  }

  private getFileNameFromUri(uri: string): string {
    const sanitizedUri = uri.split('?')[0];
    const lastSlash = sanitizedUri.lastIndexOf('/');
    const encodedName = lastSlash >= 0 ? sanitizedUri.substring(lastSlash + 1) : sanitizedUri;
    const fileName = decodeURIComponent(encodedName || '').trim();
    const normalizedFileName = fileName.replace(/[\\/:*?"<>|,]/g, '_');
    return normalizedFileName.length > 0 ? normalizedFileName : `file-${Date.now()}`;
  }



  private async applyAutoSwitchOrientation(): Promise<void> {
    if (!this.device?.autoSwitchOrientation || this.videoWidth <= 0 || this.videoHeight <= 0) {
      return;
    }
    if (this.isManualRotateMode) {
      LoggerControlPage.info('[ControlPage] applyAutoSwitchOrientation skipped because manual rotate mode is active');
      return;
    }

    const shouldLandscape = this.videoWidth > this.videoHeight;
    const targetOrientation = shouldLandscape ? 'landscape' : 'portrait';
    if (targetOrientation === this.appliedAutoOrientation) {
      return;
    }

    try {
      // Avoid forcing a window orientation change when the display is already
      // in the target direction.  Calling setPreferredOrientation here during
      // the first video handshake can recreate the XComponent surface while
      // the decoder is already bound to it, which leaves an intermittent black
      // frame (and drops early touch events) on some devices.
      const currentOrientation = display.getDefaultDisplaySync().orientation;
      const currentIsLandscape = currentOrientation === display.Orientation.LANDSCAPE ||
        currentOrientation === display.Orientation.LANDSCAPE_INVERTED;
      if (currentIsLandscape === shouldLandscape) {
        this.isLandscape = shouldLandscape;
        this.appliedAutoOrientation = targetOrientation;
        LoggerControlPage.info(
          `[ControlPage] applyAutoSwitchOrientation skipped window update; current display already ${targetOrientation}`
        );
        return;
      }

      const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
      const windowClass = await window.getLastWindow(ctx);
      await windowClass.setPreferredOrientation(
        shouldLandscape ? window.Orientation.AUTO_ROTATION_LANDSCAPE : window.Orientation.PORTRAIT
      );
      LoggerControlPage.info(
        `[ControlPage] applyAutoSwitchOrientation target=${shouldLandscape ? 'landscape' : 'portrait'} windowOrientation=${shouldLandscape ? window.Orientation.AUTO_ROTATION_LANDSCAPE : window.Orientation.PORTRAIT} (${this.describeWindowOrientation(shouldLandscape ? window.Orientation.AUTO_ROTATION_LANDSCAPE : window.Orientation.PORTRAIT)})`
      );
      this.isLandscape = shouldLandscape;
      this.appliedAutoOrientation = targetOrientation;
    } catch (err) {
      LoggerControlPage.error('Apply auto switch orientation failed:', err);
    }
  }

  async setFullScreen() {
    try {
      const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
      const windowClass = await window.getLastWindow(ctx);
      // 设置全屏布局
      await windowClass.setWindowLayoutFullScreen(true);
      // 隐藏状态栏和导航栏
      await windowClass.setWindowSystemBarEnable([]);
      // 允许根据传感器自动旋转，支持横屏，但受限于系统的旋转锁定
      await windowClass.setPreferredOrientation(window.Orientation.AUTO_ROTATION_RESTRICTED);
      LoggerControlPage.info(
        `[ControlPage] setFullScreen apply windowOrientation=${window.Orientation.AUTO_ROTATION_RESTRICTED} (${this.describeWindowOrientation(window.Orientation.AUTO_ROTATION_RESTRICTED)})`
      );
    } catch (err) {
      LoggerControlPage.error('Set fullscreen failed:', err);
    }
  }

  // 启动自动隐藏定时器
  startAutoHideTimer() {
    this.clearAutoHideTimer();
    this.autoHideTimer = setTimeout(() => {
      if (!this.showControlPanel && this.containerWidth > 0) {
        // 贴边隐藏：只露出一半
        const hiddenX = this.fabDockedLeft
          ? -this.FAB_SIZE / 2           // 左侧藏起来
          : this.containerWidth - this.FAB_SIZE / 2;  // 右侧藏起来
        this.getUIContext().animateTo({ duration: 300, curve: Curve.EaseInOut }, () => {
          this.fabX = hiddenX;
        })
      }
    }, 3000) as number;
  }
  
  // 清除自动隐藏定时器
  clearAutoHideTimer() {
    if (this.autoHideTimer !== -1) {
      clearTimeout(this.autoHideTimer);
      this.autoHideTimer = -1;
    }
  }
  
  // 显示悬浮按钮
  showFab() {
    if (this.containerWidth > 0) {
      const visibleX = this.fabDockedLeft
        ? 20                                          // 左侧显示位置
        : this.containerWidth - this.FAB_SIZE - 20;    // 右侧显示位置
      this.getUIContext().animateTo({ duration: 300, curve: Curve.EaseInOut }, () => {
        this.fabX = visibleX;
      })
      this.startAutoHideTimer();
    }
  }
  
  // 切换控制面板
  toggleControlPanel() {
    // 如果当前是隐藏状态(靠边)，先显示出来
    const isHiddenRight = this.fabX > this.containerWidth - this.FAB_SIZE;
    const isHiddenLeft = this.fabX < 0;
    if (this.containerWidth > 0 && (isHiddenRight || isHiddenLeft)) {
        this.showFab();
        return;
    }

    if (this.showControlPanel || this.fabExpandProgress > 0.01) {
      this.collapseControlPanel();
    } else {
      this.expandControlPanel();
    }
  }

  // 初始化悬浮按钮位置
  initFabPosition() {
    if (this.containerWidth > 0 && this.containerHeight > 0 && !this.checkFabPosition) {
       this.fabX = this.containerWidth - this.FAB_SIZE - 20; // 默认右侧
       // 横竖屏分开设置初始落点，便于分别调节
       const isLandscapeLayout = this.containerWidth > this.containerHeight;
       let targetY = this.containerHeight * (isLandscapeLayout ? 0.50 : 0.70);
       if (targetY < 50) targetY = 50;
       const maxY = this.containerHeight - this.FAB_SIZE - this.BOTTOM_SAFE_AREA;
       if (targetY > maxY) targetY = maxY;
       this.fabY = targetY;
       this.checkFabPosition = true;
    }
  }

  // 计算视频显示尺寸 - 保持比例
  calcVideoDisplaySize() {
    if (this.containerWidth === 0 || this.containerHeight === 0 || this.videoWidth === 0 || this.videoHeight === 0) {
      return;
    }

    const containerRatio = this.containerWidth / this.containerHeight;
    const videoRatio = this.videoWidth / this.videoHeight;

    if (containerRatio > videoRatio) {
      // 容器比视频宽，以高度为基准
      this.displayXComponentHeight = this.containerHeight;
      this.displayXComponentWidth = this.containerHeight * videoRatio;
    } else {
      // 容器比视频窄，以宽度为基准
      this.displayXComponentWidth = this.containerWidth;
      this.displayXComponentHeight = this.containerWidth / videoRatio;
    }
    
    // 重新校准悬浮按钮位置（如果有必要）
    if (this.checkFabPosition) {
      // 简单的越界检查，防止resize后按钮跑到看不见的地方
       if (this.fabX > this.containerWidth) this.fabX = this.containerWidth - this.FAB_SIZE;
       if (this.fabY > this.containerHeight) this.fabY = this.containerHeight - this.FAB_SIZE;
    }
  }
  
  @Builder
  private PullFileBrowser() {
    Column() {
      Row({ space: 8 }) {
        Button() {
          SymbolGlyph($r('sys.symbol.arrow_left'))
            .fontSize(20)
            .fontColor([$r('app.color.text_primary')])
        }
        .width(40)
        .height(40)
        .backgroundColor(Color.Transparent)
        .borderRadius(20)
        .enabled(this.remoteDirectoryPath !== '/' && !this.remoteDirectoryLoading)
        .opacity(this.remoteDirectoryPath === '/' ? 0.35 : 1)
        .onClick(() => {
          void this.loadRemoteDirectory(getRemoteParentPath(this.remoteDirectoryPath));
        })

        Text(this.remoteDirectoryPath)
          .fontSize(14)
          .fontColor($r('app.color.text_secondary'))
          .layoutWeight(1)
          .maxLines(1)
          .textOverflow({ overflow: TextOverflow.Ellipsis })
      }
      .width('100%')
      .height(48)
      .padding({ left: 8, right: 16 })
      .backgroundColor($r('app.color.remote_file_browser_surface'))

      if (this.remoteDirectoryLoading) {
        Column({ space: 16 }) {
          LoadingProgress()
            .width(48)
            .height(48)
          Text($r('app.string.pull_file_loading'))
            .fontSize(14)
            .fontColor($r('app.color.text_secondary'))
        }
        .layoutWeight(1)
        .width('100%')
        .justifyContent(FlexAlign.Center)
      } else if (this.remoteDirectoryError.length > 0) {
        Column({ space: 16 }) {
          Text(this.remoteDirectoryError)
            .fontSize(14)
            .fontColor($r('app.color.text_secondary'))
            .textAlign(TextAlign.Center)
            .maxLines(5)

          Button($r('app.string.pull_file_retry'))
            .backgroundColor($r('app.color.btn_primary'))
            .fontColor('#FFFFFF')
            .onClick(() => {
              void this.loadRemoteDirectory(this.remoteDirectoryPath);
            })
        }
        .layoutWeight(1)
        .width('100%')
        .padding(24)
        .justifyContent(FlexAlign.Center)
      } else if (this.remoteDirectoryEntries.length === 0) {
        Column() {
          Text($r('app.string.pull_file_empty_directory'))
            .fontSize(14)
            .fontColor($r('app.color.text_secondary'))
        }
        .layoutWeight(1)
        .width('100%')
        .justifyContent(FlexAlign.Center)
      } else {
        List({ scroller: this.remoteBrowserScroller }) {
          ForEach(this.remoteDirectoryEntries, (entry: libscrcpy.RemoteFileEntry) => {
            ListItem() {
              Row({ space: 12 }) {
                if (entry.isDirectory) {
                  SymbolGlyph($r('sys.symbol.folder'))
                    .fontSize(24)
                    .fontColor([$r('app.color.btn_primary')])
                } else {
                  SymbolGlyph($r('sys.symbol.doc_text'))
                    .fontSize(24)
                    .fontColor([$r('app.color.text_secondary')])
                }

                Column({ space: 4 }) {
                  Text(entry.name)
                    .fontSize(15)
                    .fontColor($r('app.color.text_primary'))
                    .maxLines(1)
                    .textOverflow({ overflow: TextOverflow.Ellipsis })
                    .width('100%')

                  Text(entry.isDirectory
                    ? this.formatRemoteFileTime(entry.mtime)
                    : `${this.formatRemoteFileSize(entry.size)}  ${this.formatRemoteFileTime(entry.mtime)}`)
                    .fontSize(12)
                    .fontColor($r('app.color.text_secondary'))
                    .maxLines(1)
                    .textOverflow({ overflow: TextOverflow.Ellipsis })
                    .width('100%')
                }
                .layoutWeight(1)
                .alignItems(HorizontalAlign.Start)

                if (entry.isDirectory) {
                  SymbolGlyph($r('sys.symbol.chevron_right'))
                    .fontSize(18)
                    .fontColor([$r('app.color.text_secondary')])
                }
              }
              .width('100%')
              .height(64)
              .padding({ left: 16, right: 16 })
              .opacity(entry.isDirectory || entry.isRegularFile ? 1 : 0.45)
              .onClick(() => {
                void this.handleRemoteEntryClick(entry);
              })
            }
          }, (entry: libscrcpy.RemoteFileEntry): string => entry.path)
        }
        .layoutWeight(1)
        .width('100%')
        .divider({ strokeWidth: 0.5, color: $r('app.color.text_tertiary'), startMargin: 52 })
        .nestedScroll({
          scrollForward: NestedScrollMode.PARENT_FIRST,
          scrollBackward: NestedScrollMode.SELF_FIRST
        })
      }

      if (this.remoteBrowserMode === this.REMOTE_BROWSER_MODE_SEND) {
        Row() {
          Button($r('app.string.send_file_select_current_directory'))
            .width('100%')
            .height(44)
            .backgroundColor($r('app.color.btn_primary'))
            .fontColor('#FFFFFF')
            .enabled(!this.remoteDirectoryLoading && this.remoteDirectoryError.length === 0)
            .onClick(() => {
              this.confirmSendFileTargetDirectory();
            })
        }
        .width('100%')
        .padding({ left: 16, right: 16, top: 12, bottom: 16 })
        .backgroundColor($r('app.color.remote_file_browser_bg'))
      }
    }
    .width('100%')
    .height('100%')
    .backgroundColor($r('app.color.remote_file_browser_bg'))
  }

  @Builder
  private AdbConsoleContent() {
    AdbConsoleView({
      deviceName: this.device?.name ?? '',
      deviceAddress: this.device ? `${this.device.address}:${this.device.adbPort}` : '',
      connected: this.isConnected,
      manageMode: this.adbConsoleManageMode,
      executing: this.adbCommandExecuting,
      onRequestClose: (): void => {
        this.showAdbConsole = false;
      },
      executeCommand: (command: string, timeoutSeconds: number): Promise<AdbExecOutcome> => {
        return this.executeAdbCommand(command, timeoutSeconds);
      }
    })
  }

  private async executeAdbCommand(command: string, timeoutSeconds: number): Promise<AdbExecOutcome> {
    const client = this.nativeClient;
    if (!this.isConnected || !client || !client.isAdbReady()) {
      throw new Error(this.getResString($r('app.string.adb_console_disconnected_hint')));
    }
    if (this.adbCommandExecuting) {
      throw new Error(this.getResString($r('app.string.adb_console_executing')));
    }
    this.adbCommandExecuting = true;
    try {
      // 不自动重试任意用户命令，避免有副作用的命令被重复执行。
      return await AdbCommandExecutor.execute(command, timeoutSeconds,
        (script: string): Promise<libscrcpy.AdbShellCommandResult> => client.execShellSensitive(script));
    } finally {
      this.adbCommandExecuting = false;
    }
  }

  @Builder
  private TransferCenterSheetContent() {
    TransferCenterSheetView({
      onClose: (): void => {
        this.showTransferCenterSheet = false;
      }
    })
  }

  @Builder
  private PullFileBrowserModal() {
    HdsNavigation() {
      this.PullFileBrowser()
    }
    .titleMode(HdsNavigationTitleMode.MODAL)
    .hideBackButton(true)
    .hideToolBar(true)
    .navBarWidth('100%')
    .titleBar(HdsImmersiveHelper.buildModalTitleBarOptions(
      this.remoteBrowserMode === this.REMOTE_BROWSER_MODE_SEND
        ? $r('app.string.send_file_browser_title')
        : $r('app.string.pull_file_browser_title'),
      [
        {
          icon: $r('sys.symbol.arrow_clockwise'),
          action: (): void => {
            void this.loadRemoteDirectory(this.remoteDirectoryPath);
          }
        },
        {
          icon: $r('sys.symbol.xmark'),
          action: (): void => {
            this.closePullFileBrowser();
          }
        }
      ]
    ))
    .bindToScrollable([this.remoteBrowserScroller])
    .backgroundColor($r('app.color.remote_file_browser_bg'))
  }

  build() {
    Stack() {
      Column() {
      // 主内容区域（视频 + 悬浮按钮）
      Stack() {
        // Loading indicator - 支持深色/浅色模式
        if (this.showLoading) {
          Column() {
            // 加载动画
            LoadingProgress()
              .width(64)
              .height(64)
              .color($r('sys.color.ohos_id_color_text_primary'))

            // 连接状态文字
            Text(`${this.connectionStatus} (${this.stepTime}s)`)
              .fontSize(16)
              .fontWeight(FontWeight.Medium)
              .fontColor($r('sys.color.ohos_id_color_text_primary'))
              .margin({ top: 20 })
              .animation({ duration: 300, curve: Curve.EaseInOut })

            // 设备名提示
            if (this.device?.name) {
              Text(this.device.name)
                .fontSize(13)
                .fontColor($r('sys.color.ohos_id_color_text_secondary'))
                .margin({ top: 8 })
            }
          }
          .width('100%')
          .height('100%')
          .justifyContent(FlexAlign.Center)
          .backgroundColor($r('sys.color.ohos_id_color_background'))
          .zIndex(100)
          .transition(TransitionEffect.OPACITY.animation({ duration: 400, curve: Curve.EaseOut }))
        }
        
        // 视频显示区域容器 - 用于获取可用空间
        Stack({ alignContent: Alignment.Center }) {
          if (this.renderVideoSurface) {
            XComponent({
              id: 'video_surface',
              type: XComponentType.SURFACE,
              controller: this.xComponentController,
              libraryname: 'scrcpy_native'
            })
              .onLoad((nativeContext: object) => {
                const xComponentContext = nativeContext as NativeXComponentContext;
                if (!xComponentContext.registerNativeXComponent()) {
                  LoggerControlPage.error('Failed to register NativeXComponent callbacks');
                  return;
                }
                this.surfaceId = this.xComponentController.getXComponentSurfaceId();
                this.surfaceReady = true;

                // 尝试启动 Native Session
                this.startNativeSession();
              })
              .width(this.displayXComponentWidth > 0 ? this.displayXComponentWidth : '100%')
              .height(this.displayXComponentHeight > 0 ? this.displayXComponentHeight : '100%')
              .backgroundColor($r('sys.color.black'))
          } else {
            Column()
              .width(this.displayXComponentWidth > 0 ? this.displayXComponentWidth : '100%')
              .height(this.displayXComponentHeight > 0 ? this.displayXComponentHeight : '100%')
              .backgroundColor($r('sys.color.black'))
          }
        }
        .width('100%')
        .height('100%')
        .backgroundColor('#000000') // 背景黑色，作为信箱模式的黑边
        .onAreaChange((_: Area, newArea: Area) => {
          // 获取容器实际尺寸(vp)
          this.containerWidth = newArea.width as number;
          this.containerHeight = newArea.height as number;
          LoggerControlPage.debug(`Container size changed: ${this.containerWidth}x${this.containerHeight}`);

          // 重新计算视频显示尺寸
          this.calcVideoDisplaySize();
          this.initFabPosition();
        })
        
        // 悬浮控制按钮
        if (this.isFabPanelInteractiveExpanded()) {
          this.FabCenterGlowNode()

          ForEach(this.getFabActions(), (item: FabActionItem, actionIndex: number) => {
            if (item.usesPasteButton) {
              this.FabPasteActionNode(actionIndex, this.getFabActions().length)
            } else {
              this.FabSymbolActionNode(item, actionIndex, this.getFabActions().length)
            }
          }, (item: FabActionItem) => `${item.id}`)
        }

        this.MainFabNode()

        if (this.showManualUnlockPrompt && !this.showControlPanel) {
          this.ManualUnlockPrompt()
        }
      }
      .width('100%')
      .layoutWeight(1) // 占用剩余空间，让底部导航栏不覆盖视频
      .backgroundColor($r('sys.color.ohos_id_color_background'))
      .clip(false) // 允许悬浮按钮超出边界，实现吸边半隐藏效果
      
      // 底部导航栏
      if (this.device?.showBottomNavBar) {
        Row({ space: 12 }) {
          Button() {
            Image($rawfile(this.getBottomPullDownIconName(true)))
              .width(20)
              .height(20)
          }
          .width(56)
          .height(52)
          .backgroundColor(Color.Transparent)
          .borderRadius(26)
          .onClick(() => {
            this.expandNotificationPanel();
          })

          // 返回键
          Button() {
            SymbolGlyph($r('sys.symbol.arrow_left'))
              .fontSize(24)
              .fontColor([$r('sys.color.ohos_id_color_text_primary')])
          }
          .width(52)
          .height(52)
          .backgroundColor(Color.Transparent)
          .borderRadius(26)
          .onClick(() => {
            this.sendKeyToWorker(KeyCode.KEYCODE_BACK);
          })

          // 主页键
          Button() {
            SymbolGlyph($r('sys.symbol.house'))
              .fontSize(24)
              .fontColor([$r('sys.color.ohos_id_color_text_primary')])
          }
          .width(52)
          .height(52)
          .backgroundColor(Color.Transparent)
          .borderRadius(26)
          .onClick(() => {
            this.sendKeyToWorker(KeyCode.KEYCODE_HOME);
          })

          // 多任务键
          Button() {
            SymbolGlyph($r('sys.symbol.square'))
              .fontSize(24)
              .fontColor([$r('sys.color.ohos_id_color_text_primary')])
          }
          .width(52)
          .height(52)
          .backgroundColor(Color.Transparent)
          .borderRadius(26)
          .onClick(() => {
            this.sendKeyToWorker(KeyCode.KEYCODE_APP_SWITCH);
          })

          Button() {
            Image($rawfile(this.getBottomPullDownIconName(false)))
              .width(20)
              .height(20)
          }
          .width(56)
          .height(52)
          .backgroundColor(Color.Transparent)
          .borderRadius(26)
          .onClick(() => {
            this.expandSettingsPanel();
          })
        }
        .width('100%')
        .height(45)
        .justifyContent(FlexAlign.SpaceAround)
        .backgroundColor($r('sys.color.ohos_id_color_background'))
      }
    }
      .width('100%')
      .height('100%')
      .backgroundColor($r('sys.color.ohos_id_color_background'))
      .expandSafeArea([SafeAreaType.SYSTEM], [SafeAreaEdge.TOP, SafeAreaEdge.BOTTOM])
      .bindSheet($$this.showPullFileBrowser, this.PullFileBrowserModal(), {
        height: SheetSize.LARGE,
        detents: [SheetSize.LARGE, SheetSize.MEDIUM],
        preferType: SheetType.BOTTOM,
        showClose: false,
        dragBar: false,
        backgroundColor: $r('sys.color.ohos_id_color_background'),
        onDisappear: () => {
          this.handlePullFileBrowserDisappear();
        }
      })

    }
    .id(this.KEYBOARD_FOCUS_ID)
    .width('100%')
    .height('100%')
    .backgroundColor($r('sys.color.ohos_id_color_background'))
    .focusable(true)
    .defaultFocus(true)
    .focusOnTouch(true)
    .onKeyEvent((event: KeyEvent): boolean => {
      return this.handleKeyboardEvent(event);
    })
    .onBlur(() => {
      this.keyboardUhid?.resetAll();
    })
    .bindSheet($$this.showTransferCenterSheet, this.TransferCenterSheetContent(), {
      height: SheetSize.MEDIUM,
      detents: [SheetSize.MEDIUM, SheetSize.LARGE],
      preferType: SheetType.BOTTOM,
      showClose: false,
      dragBar: true,
      backgroundColor: $r('app.color.bg_primary')
    })
  }
}
