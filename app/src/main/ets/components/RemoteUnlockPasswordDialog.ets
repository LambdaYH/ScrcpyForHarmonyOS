@CustomDialog
export struct RemoteUnlockPasswordDialog {
  controller?: CustomDialogController;
  onConfirm: (password: string) => void = (_password: string): void => {};
  @State private passwordInput: string = '';
  private submitted: boolean = false;

  aboutToDisappear(): void {
    this.passwordInput = '';
  }

  private submitPassword(password: string): void {
    if (this.submitted || !password.trim()) {
      return;
    }
    this.submitted = true;
    this.passwordInput = '';
    this.onConfirm(password);
  }

  build() {
    Column({ space: 16 }) {
      Text($r('app.string.remote_manual_unlock'))
        .fontSize(20)
        .fontWeight(FontWeight.Medium)
        .fontColor($r('app.color.text_primary'))
        .width('100%')

      TextInput({
        text: this.passwordInput,
        placeholder: $r('app.string.remote_manual_unlock_password_hint')
      })
        .id('remote_unlock_password_input')
        .height(48)
        .type(InputType.Password)
        .showPasswordIcon(false)
        .enableAutoFill(false)
        .defaultFocus(true)
        .enterKeyType(EnterKeyType.Done)
        .onChange((text: string): void => {
          this.passwordInput = text;
        })
        .onSubmit((_enterKey: EnterKeyType, event: SubmitEvent): void => {
          this.submitPassword(event.text);
        })

      Row({ space: 8 }) {
        Button($r('app.string.cancel'))
          .height(40)
          .layoutWeight(1)
          .fontColor($r('app.color.btn_primary'))
          .backgroundColor($r('app.color.bg_primary'))
          .onClick((): void => this.controller?.close())

        Button($r('app.string.remote_manual_unlock'))
          .id('remote_unlock_submit')
          .height(40)
          .layoutWeight(1)
          .fontColor(Color.White)
          .backgroundColor($r('app.color.btn_primary'))
          .enabled(this.passwordInput.trim().length > 0)
          .onClick((): void => this.submitPassword(this.passwordInput))
      }
      .width('100%')
    }
    .width('88%')
    .constraintSize({ maxWidth: 340 })
    .padding(20)
    .borderRadius(24)
    .backgroundColor($r('app.color.bg_card'))
  }
}
