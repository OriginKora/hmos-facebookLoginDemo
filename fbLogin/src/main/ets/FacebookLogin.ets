import { bundleManager, common, Want } from '@kit.AbilityKit'
import { ComponentContent, UIContext } from '@kit.ArkUI'
import { url } from '@kit.ArkTS'
import { BusinessError } from '@kit.BasicServicesKit'
import util from '@ohos.util'
import webview from '@ohos.web.webview'
import { logger } from './utils/LoggerUtils'

const TAG = 'FacebookLogin'

export enum FacebookLoginMode {
  NATIVE_WITH_FALLBACK = 'NATIVE_WITH_FALLBACK',
  NATIVE_ONLY = 'NATIVE_ONLY',
  WEB_ONLY = 'WEB_ONLY'
}

export enum FacebookLoginErrorCode {
  INVALID_ARGUMENT = 1000,
  NATIVE_UNAVAILABLE = 1001,
  NATIVE_START_FAILED = 1002,
  WEB_START_FAILED = 1003,
  WEB_LOAD_FAILED = 1004,
  AUTHORIZATION_FAILED = 1005,
  INVALID_RESULT = 1006,
  LOGIN_IN_PROGRESS = 1007,
  RESPONSE_VALIDATION_FAILED = 1008,
  INTERNAL_ERROR = 1099
}

const LOGIN_ERROR_MESSAGES: Record<number, string> = {
  1000: 'Invalid login arguments.',
  1001: 'Facebook App login is unavailable. Install Facebook App or use Web login.',
  1002: 'Failed to start Facebook App login.',
  1003: 'Failed to open Facebook Web login.',
  1004: 'Failed to load Facebook Web login.',
  1005: 'Facebook authorization failed.',
  1006: 'Facebook login returned an invalid result.',
  1007: 'A Facebook login is already in progress.',
  1008: 'Facebook login response validation failed.',
  1099: 'An unexpected Facebook login error occurred.'
}

// ArkTS 仅允许抛出 Error 类；登录流程和 Web 弹窗共用这个内部错误。
class FacebookLoginError extends Error {
  code: number

  constructor(code: FacebookLoginErrorCode) {
    super(LOGIN_ERROR_MESSAGES[code])
    this.name = 'FacebookLoginError'
    this.code = code
  }
}

export type FacebookLoginAuthType = 'rerequest' | 'reauthorize' | ''

export interface FacebookLoginConfig {
  appId: string;
  className: string;
}

export interface FacebookLoginParams {
  mode?: FacebookLoginMode;
  permissions?: string[];
  authType?: FacebookLoginAuthType;
}

export interface FacebookLoginResult {
  // 0 表示成功，-1 表示用户取消；失败通过 err 返回。
  resultCode: number;

  // 成功时为访问令牌，取消时为空字符串。
  accessToken: string;

  // 以下为登录成功时的附加信息，不作为成功判定条件；取消时不返回。
  expiresIn?: string;
  idToken?: string;
  signedRequest?: string;

  // 权限以逗号分隔，保持 Facebook 返回的权限表达方式。
  grantedScopes?: string;
  deniedScopes?: string;
  graphDomain?: string;
  dataAccessExpirationTime?: string;
}

export class FacebookLogin {
  private appId: string
  private className: string
  private static loginInProgress: boolean = false

  constructor(config: FacebookLoginConfig) {
    if (!config || typeof config.appId !== 'string' || config.appId.trim().length === 0) {
      throw new Error('Facebook appId is empty')
    }
    if (typeof config.className !== 'string' || config.className.trim().length === 0) {
      throw new Error('Facebook className is empty')
    }
    this.appId = config.appId.trim()
    this.className = config.className
  }

  public login(context: UIContext, params: FacebookLoginParams | undefined,
    callback: (err: BusinessError | null, data?: FacebookLoginResult) => void): void {
    if (typeof callback !== 'function') {
      throw new FacebookLoginError(FacebookLoginErrorCode.INVALID_ARGUMENT)
    }

    // 参数默认值和校验。权限未传或为空数组时使用默认权限。
    const mode = params?.mode ?? FacebookLoginMode.NATIVE_WITH_FALLBACK
    const authType = params?.authType ?? 'rerequest'
    const requestedPermissions = params?.permissions
    if (!context || (params !== undefined && (params === null || typeof params !== 'object')) ||
      ![FacebookLoginMode.NATIVE_WITH_FALLBACK, FacebookLoginMode.NATIVE_ONLY,
        FacebookLoginMode.WEB_ONLY].includes(mode) ||
      !['rerequest', 'reauthorize', ''].includes(authType) ||
      (requestedPermissions !== undefined && (!Array.isArray(requestedPermissions) ||
      requestedPermissions.some((permission: string) => typeof permission !== 'string' || !permission.trim())))) {
      callback({
        name: 'FacebookLoginError', code: FacebookLoginErrorCode.INVALID_ARGUMENT,
        message: LOGIN_ERROR_MESSAGES[FacebookLoginErrorCode.INVALID_ARGUMENT]
      })
      return
    }

    // 登录未结束时拒绝重复调用，避免重复打开授权页面。
    if (FacebookLogin.loginInProgress) {
      callback({
        name: 'FacebookLoginError', code: FacebookLoginErrorCode.LOGIN_IN_PROGRESS,
        message: LOGIN_ERROR_MESSAGES[FacebookLoginErrorCode.LOGIN_IN_PROGRESS]
      })
      return
    }
    FacebookLogin.loginInProgress = true
    const permissions = requestedPermissions && requestedPermissions.length > 0
      ? requestedPermissions.join(',') : 'openid,public_profile'

    // App、Web 共用最终回调：释放占用状态，保证只返回一次，并统一英文错误信息。
    let finished = false
    const finish = (err: BusinessError | null, data?: FacebookLoginResult): void => {
      if (finished) {
        return
      }
      finished = true
      FacebookLogin.loginInProgress = false
      if (err && err.code !== 0) {
        const code = err.name === 'FacebookLoginError' && LOGIN_ERROR_MESSAGES[err.code]
          ? err.code : FacebookLoginErrorCode.INTERNAL_ERROR
        callback({ name: 'FacebookLoginError', code: code, message: LOGIN_ERROR_MESSAGES[code] })
        return
      }
      callback(null, data)
    }

    // 只走 Web 时，直接打开 Web 登录页面。
    if (mode === FacebookLoginMode.WEB_ONLY) {
      this.loginForWeb(context, permissions, authType).then(data => finish(null, data), finish)
      return
    }

    // App 成功或取消都直接返回；只有融合模式且 App 渠道不可用时才回退 Web。
    this.loginForApp(context, permissions, authType, (err, data) => {
      if (mode === FacebookLoginMode.NATIVE_WITH_FALLBACK && err?.code === FacebookLoginErrorCode.NATIVE_UNAVAILABLE) {
        this.loginForWeb(context, permissions, authType).then(data => finish(null, data), finish)
        return
      }
      finish(err, data)
    })
  }

  private loginForApp(context: UIContext, permissions: string, authType: FacebookLoginAuthType,
    callback: (err: BusinessError | null, data?: FacebookLoginResult) => void): void {
    // 通过桥接查询 Facebook App 是否可用；检查异常不能当成未安装。
    // let canOpen: boolean
    // try {
    //   const link = 'bridgesdk://com.openharmony.bridgesdk/sdk?package=com.facebook.katana'
    //   canOpen = bundleManager.canOpenLink(link)
    //   logger.info(TAG, 'canOpenLink: ' + JSON.stringify({ link: link, canOpen: canOpen }))
    // } catch (error) {
    //   logger.error(TAG, 'canOpenLink error: ' + JSON.stringify(error))
    //   callback(new FacebookLoginError(FacebookLoginErrorCode.NATIVE_START_FAILED))
    //   return
    // }
    // if (!canOpen) {
    //   callback(new FacebookLoginError(FacebookLoginErrorCode.NATIVE_UNAVAILABLE))
    //   return
    // }

    // App 登录需要宿主 Ability 的应用名和组件名。
    let ctx: common.UIAbilityContext
    try {
      ctx = context.getHostContext() as common.UIAbilityContext
      if (!ctx || !ctx.applicationInfo || !ctx.abilityInfo) {
        throw new FacebookLoginError(FacebookLoginErrorCode.INVALID_ARGUMENT)
      }
    } catch (_error) {
      callback(new FacebookLoginError(FacebookLoginErrorCode.INVALID_ARGUMENT))
      return
    }

    const state = JSON.stringify({ '0_auth_logger_id': util.generateRandomUUID() })
    const nonce = util.generateRandomUUID()
    const want: Want = {
      bundleName: 'com.facebook.katana',
      abilityName: 'com.facebook.katana.ProxyAuth',
      parameters: {
        'baseBundleName': ctx.applicationInfo.name || '',
        'baseAbilityName': ctx.abilityInfo.name || '',
        'ohos.extra.param.key.ancoComponentName': this.className,
        'client_id': this.appId,
        'facebook_sdk_version': '18.2.3',
        'scope': permissions,
        'e2e': util.generateRandomUUID(),
        'state': state,
        'response_type': 'id_token,token,signed_request,graph_domain',
        'nonce': nonce,
        'return_scopes': 'true',
        'legacy_override': 'v16.0',
        'auth_type': authType,
        'reset_messenger_state': 'false',
        'fail_on_logged_out': true,
        'default_audience': 'only_me',
        'fx_app': 'FACEBOOK',
        'skip_dedupe': true
      }
    }

    try {
      logger.info(TAG, 'startAbilityForResult want: ' + JSON.stringify(want))
      ctx.startAbilityForResult(want, (err, result) => {
        logger.info(TAG, 'startAbilityForResult err: ' + JSON.stringify(err))
        logger.info(TAG, 'startAbilityForResult result: ' + JSON.stringify(result))

        // 失败：16000001 表示目标 Ability 不存在，供上层决定是否回退 Web。
        if (err && err.code !== 0) {
          callback(new FacebookLoginError(err.code === 16000001
            ? FacebookLoginErrorCode.NATIVE_UNAVAILABLE : FacebookLoginErrorCode.NATIVE_START_FAILED))
          return
        }

        // -1 但带有 parameters 时继续处理登录结果；没有 want，或 -1 且没有 parameters 才算取消。
        if (!result?.want || (result.resultCode === -1 && !result.want.parameters)) {
          callback(null, { resultCode: -1, accessToken: '' })
          return
        }

        // 成功返回：检查请求关联和 access_token，再返回统一的登录结果。
        let data: FacebookLoginResult
        try {
          const raw = (result.want.parameters ?? {}) as Record<string, Object>
          if (typeof raw !== 'object' || Array.isArray(raw)) {
            throw new FacebookLoginError(FacebookLoginErrorCode.INVALID_RESULT)
          }
          if (raw['state'] !== undefined && raw['state'] !== state) {
            throw new FacebookLoginError(FacebookLoginErrorCode.RESPONSE_VALIDATION_FAILED)
          }
          data = this.normalizeLoginResult(raw)
        } catch (error) {
          callback(error as BusinessError)
          return
        }
        callback(null, data)
      })
    } catch (error) {
      // 捕获调用接口时同步抛出的启动异常，异步结果由上面的 callback 处理。
      logger.error(TAG, 'startAbilityForResult exception: ' + JSON.stringify(error))
      callback(new FacebookLoginError((error as BusinessError)?.code === 16000001
        ? FacebookLoginErrorCode.NATIVE_UNAVAILABLE : FacebookLoginErrorCode.NATIVE_START_FAILED))
    }
  }

  private async loginForWeb(context: UIContext, permissions: string,
    authType: FacebookLoginAuthType): Promise<FacebookLoginResult> {
    const state = JSON.stringify({ '0_auth_logger_id': util.generateRandomUUID() })
    const nonce = util.generateRandomUUID()
    const redirectUri = 'fbconnect://cct.' + this.appId
    const query: Record<string, string> = {
      'client_id': this.appId,
      'redirect_uri': redirectUri,
      'display': 'touch',
      'sdk': 'android-18.2.3',
      'sso': 'chrome_custom_tab',
      'scope': permissions,
      'state': state,
      'nonce': nonce,
      'auth_type': authType,
      'response_type': 'id_token,token,signed_request,graph_domain',
      'return_scopes': 'true'
    }
    const queryParams = new url.URLParams()
    for (let key of Object.keys(query)) {
      queryParams.append(key, query[key])
    }
    const redirect = await WebOAuthController.open(context,
      'https://m.facebook.com/v16.0/dialog/oauth?' + queryParams.toString(), redirectUri)
    if (redirect === undefined) {
      return { resultCode: -1, accessToken: '' }
    }
    const raw: Record<string, Object> = {}
    try {
      const parsed = new url.URL(redirect)
      if (parsed.protocol + '//' + parsed.host + parsed.pathname !== redirectUri) {
        throw new FacebookLoginError(FacebookLoginErrorCode.RESPONSE_VALIDATION_FAILED)
      }
      // query 和 fragment 都可能包含返回字段；拒绝重复字段，避免覆盖 state/token。
      const parts = [parsed.search.substring(1), parsed.hash.substring(1)]
      for (let part of parts) {
        for (let pair of part.split('&')) {
          if (!pair) {
            continue
          }
          const separator = pair.indexOf('=')
          const key = decodeURIComponent(separator < 0 ? pair : pair.substring(0, separator))
          if (Object.keys(raw).includes(key)) {
            throw new FacebookLoginError(FacebookLoginErrorCode.INVALID_RESULT)
          }
          raw[key] = decodeURIComponent((separator < 0 ? '' : pair.substring(separator + 1)).split('+').join(' '))
        }
      }
    } catch (error) {
      if ((error as BusinessError)?.name === 'FacebookLoginError') {
        throw error as Error
      }
      throw new FacebookLoginError(FacebookLoginErrorCode.INVALID_RESULT)
    }
    if (raw['state'] !== state) {
      throw new FacebookLoginError(FacebookLoginErrorCode.RESPONSE_VALIDATION_FAILED)
    }
    return this.normalizeLoginResult(raw)
  }

  // 两个渠道共用授权错误、取消及 access_token 检查。
  private normalizeLoginResult(raw: Record<string, Object>): FacebookLoginResult {
    const errorCode = String(raw['error_code'] ?? raw['errorCode'] ?? '')
    const errorType = String(raw['error'] ?? raw['error_type'] ?? '')
    const errorReason = String(raw['error_reason'] ?? '')
    if (errorCode === '4201' || errorReason === 'UserCanceled' || errorType === 'UserCanceled') {
      return { resultCode: -1, accessToken: '' }
    }
    if ((errorCode !== '' && errorCode !== '0') || errorType || errorReason ||
    raw['error_message'] || raw['errorMessage'] || raw['error_description']) {
      throw new FacebookLoginError(FacebookLoginErrorCode.AUTHORIZATION_FAILED)
    }

    // 成功只要求 access_token 非空，两个渠道统一返回 SDK 定义的结果。
    const accessToken = raw['access_token']
    if (typeof accessToken !== 'string' || accessToken.trim().length === 0) {
      throw new FacebookLoginError(FacebookLoginErrorCode.INVALID_RESULT)
    }
    // 直接映射登录信息，不逐项校验可选字段，也不因其缺失而拒绝登录。
    return {
      resultCode: 0,
      accessToken: accessToken,
      expiresIn: String(raw['expires_in'] ?? ''),
      idToken: String(raw['id_token'] ?? ''),
      signedRequest: String(raw['signed_request'] ?? ''),
      grantedScopes: String(raw['granted_scopes'] ?? ''),
      deniedScopes: String(raw['denied_scopes'] ?? ''),
      graphDomain: String(raw['graph_domain'] ?? ''),
      dataAccessExpirationTime: String(raw['data_access_expiration_time'] ?? '')
    }
  }
}

export class WebOAuthDialogParams {
  loginUrl: string = ''
  redirectUri: string = ''
  onRedirect: (redirectUrl: string) => void = (_redirectUrl: string) => {
  }
  onError: () => void = () => {
  }
  onClose: () => void = () => {
  }

  constructor(
    loginUrl: string,
    redirectUri: string,
    onRedirect: (redirectUrl: string) => void,
    onClose: () => void,
    onError: () => void = () => {
    }
  ) {
    this.loginUrl = loginUrl
    this.redirectUri = redirectUri
    this.onRedirect = onRedirect
    this.onClose = onClose
    this.onError = onError
  }
}

@Builder
export function WebOAuthBuilder(params: WebOAuthDialogParams) {
  WebOAuthDialog({ params: params })
}

@Component
export struct WebOAuthDialog {
  params: WebOAuthDialogParams = new WebOAuthDialogParams('', '', (_redirectUrl: string) => {
  }, () => {
  })
  private controller: webview.WebviewController = new webview.WebviewController()
  @State progress: number = 0
  @State currentUrl: string = ''

  private handleRedirect(requestUrl: string | undefined): boolean {
    if (!requestUrl) {
      return false
    }

    if (requestUrl === this.params.redirectUri || requestUrl.startsWith(this.params.redirectUri + '?') ||
    requestUrl.startsWith(this.params.redirectUri + '#')) {
      this.params.onRedirect(requestUrl)
      return true
    }

    return false
  }

  build() {
    Column() {
      Row() {
        Column() {
          Text('Facebook Login')
            .fontSize(18)
            .fontWeight(FontWeight.Bold)
            .fontColor('#111111')
          Text('使用 Facebook 账号授权登录')
            .fontSize(12)
            .fontColor('#666666')
            .margin({ top: 4 })
        }
        .alignItems(HorizontalAlign.Start)
        .layoutWeight(1)

        Button('关闭')
          .fontSize(14)
          .fontColor('#1877F2')
          .backgroundColor(Color.Transparent)
          .onClick(() => {
            this.params.onClose()
          })
      }
      .width('100%')
      .height(56)
      .padding({ left: 16, right: 8 })
      .border({ width: { bottom: 1 }, color: '#EEEEEE' })

      if (this.progress > 0 && this.progress < 100) {
        Progress({ value: this.progress, total: 100 })
          .width('100%')
          .height(2)
          .color('#1877F2')
          .backgroundColor('#E7F0FF')
      } else {
        Divider()
          .height(2)
          .color(Color.Transparent)
      }

      Web({ src: this.params.loginUrl, controller: this.controller })
        .width('100%')
        .layoutWeight(1)
        .javaScriptAccess(true)
        .domStorageAccess(true)
        .imageAccess(true)
        .onControllerAttached(() => {
          try {
            this.controller.setCustomUserAgent('Mozilla/5.0 (Linux; Android 13; Mobile) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Mobile Safari/537.36')
          } catch (_error) {
          }
        })
        .onLoadIntercept((event) => {
          const requestUrl: string = event.data.getRequestUrl()
          return this.handleRedirect(requestUrl)
        })
        .onPageBegin((event) => {
          this.currentUrl = event?.url ?? ''
          this.handleRedirect(this.currentUrl)
        })
        .onProgressChange((event) => {
          this.progress = event?.newProgress ?? 0
        })
        .onPageEnd((event) => {
          this.currentUrl = event?.url ?? this.currentUrl
          this.progress = 100
        })
        .onHttpErrorReceive((event) => {
          if (event?.request.isMainFrame() && event.response.getResponseCode() >= 400) {
            this.params.onError()
          }
        })
        .onErrorReceive((event) => {
          if (event?.request.isMainFrame()) {
            this.params.onError()
          }
        })
    }
    .width('100%')
    .height('100%')
    .backgroundColor(Color.White)
  }
}

class WebOAuthController {
  static open(context: UIContext, loginUrl: string, redirectUri: string): Promise<string | undefined> {
    return new Promise<string | undefined>((resolve, reject) => {
      let finished = false
      let content: ComponentContent<WebOAuthDialogParams> | undefined = undefined
      // 跳转、关闭、加载失败和系统关闭共用一次清理，防止重复回调及弹窗泄漏。
      const finish = async (redirect?: string, error?: BusinessError, disappeared: boolean = false): Promise<void> => {
        if (finished) {
          return
        }
        finished = true
        try {
          if (content && !disappeared) {
            await context.closeBindSheet(content)
          }
        } catch (_error) {
          error = error ?? new FacebookLoginError(FacebookLoginErrorCode.WEB_START_FAILED)
        }
        try {
          content?.dispose()
        } catch (_error) {
          error = error ?? new FacebookLoginError(FacebookLoginErrorCode.WEB_START_FAILED)
        }
        if (error) {
          reject(error)
        } else {
          resolve(redirect)
        }
      }
      try {
        const params = new WebOAuthDialogParams(loginUrl, redirectUri,
          (redirect: string) => {
            finish(redirect)
          },
          () => {
            finish()
          },
          () => {
            finish(undefined, new FacebookLoginError(FacebookLoginErrorCode.WEB_LOAD_FAILED))
          })
        content = new ComponentContent<WebOAuthDialogParams>(context,
          wrapBuilder<[WebOAuthDialogParams]>(WebOAuthBuilder), params)
        context.openBindSheet(content, {
          showClose: false,
          backgroundColor: '#FFFFFF',
          dragBar: false,
          height: SheetSize.LARGE,
          preferType: SheetType.CENTER,
          onDisappear: () => {
            finish(undefined, undefined, true)
          }
        }).catch(() => {
          finish(undefined, new FacebookLoginError(FacebookLoginErrorCode.WEB_START_FAILED), true)
        })
      } catch (_error) {
        finish(undefined, new FacebookLoginError(FacebookLoginErrorCode.WEB_START_FAILED), true)
      }
    })
  }
}
