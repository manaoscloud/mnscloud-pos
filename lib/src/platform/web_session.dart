// Web build: the POS runs on the same origin as the MNSCloud API but never uses the App session
// cookie. It sends its own POS access token (memory only); the refresh token is an HttpOnly cookie
// scoped to /api/v1/pos/auth/seller, which scripts cannot read and the browser sends only there.
import 'package:http/browser_client.dart';
import 'package:http/http.dart' as http;
import 'package:web/web.dart' as web;

http.Client createHttpClient() => BrowserClient()..withCredentials = true;

/// Same-origin API base of the web bundle (served under /pos/ next to /api/v1).
String defaultApiBase() => '${web.window.location.origin}/api/v1';

const bool isWebPlatform = true;
