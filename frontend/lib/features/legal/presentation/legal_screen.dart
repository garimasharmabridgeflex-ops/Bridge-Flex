import 'package:flutter/material.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:webview_flutter/webview_flutter.dart';

import '../../../shared/constants/legal_links.dart';

/// The three public documents the app can show without leaving it.
///
/// They are the same pages App Store Connect and the website point at, so
/// there is one copy of each document and publishing an update to hosting
/// updates the app too — no release required.
enum LegalDocument {
  terms('Terms of Service', 'Terms', '/terms.html', Icons.description_outlined),
  privacy('Privacy Policy', 'Privacy', '/privacy.html', Icons.privacy_tip_outlined),
  support('Help & support', 'Support', '/support.html', Icons.help_outline_rounded);

  const LegalDocument(this.title, this.shortTitle, this.path, this.icon);

  final String title;
  final String shortTitle;
  final String path;
  final IconData icon;

  /// `embed=1` tells the page to drop its own site nav and footer, since the
  /// app supplies both — without it the reader shows a second navigation bar
  /// and links out to the marketing site inside the reader.
  String get url => '${LegalLinks.site}$path?embed=1';

  static LegalDocument fromName(String? name) => values.firstWhere(
        (doc) => doc.name == name,
        orElse: () => LegalDocument.terms,
      );

  /// Maps a URL back to a document, so cross-links inside a page (the Terms
  /// page linking to Privacy, say) keep the segmented control in sync.
  static LegalDocument? fromUrl(String url) {
    final path = Uri.tryParse(url)?.path ?? '';
    for (final doc in values) {
      if (path.endsWith(doc.path)) return doc;
    }
    return null;
  }
}

/// Reads the Terms of Service, Privacy Policy and Support pages inside the
/// app. Previously these opened (or failed to open) an external browser.
class LegalScreen extends StatefulWidget {
  const LegalScreen({super.key, this.initial = LegalDocument.terms});

  final LegalDocument initial;

  @override
  State<LegalScreen> createState() => _LegalScreenState();
}

class _LegalScreenState extends State<LegalScreen> {
  late final WebViewController _controller;
  late LegalDocument _doc = widget.initial;

  bool _loading = true;
  String? _error;

  @override
  void initState() {
    super.initState();
    // The pages are first-party and use a little inline JS for the `embed`
    // flag, the footer year and the company email sync.
    _controller = WebViewController()
      ..setJavaScriptMode(JavaScriptMode.unrestricted)
      ..setBackgroundColor(Colors.white)
      ..setNavigationDelegate(
        NavigationDelegate(
          onNavigationRequest: _onNavigationRequest,
          onPageStarted: (_) => _setState(() {
            _loading = true;
            _error = null;
          }),
          onPageFinished: (_) => _setState(() => _loading = false),
          onUrlChange: (change) {
            final doc = LegalDocument.fromUrl(change.url ?? '');
            if (doc != null && doc != _doc) _setState(() => _doc = doc);
          },
          onWebResourceError: (error) {
            // Sub-resource failures (fonts, images) must not replace a page
            // that has already loaded.
            if (error.isForMainFrame != true) return;
            _setState(() {
              _loading = false;
              _error = error.description;
            });
          },
        ),
      )
      ..loadRequest(Uri.parse(_doc.url));
  }

  void _setState(VoidCallback fn) {
    if (!mounted) return;
    setState(fn);
  }

  Future<NavigationDecision> _onNavigationRequest(NavigationRequest request) async {
    final uri = Uri.tryParse(request.url);
    if (uri == null) return NavigationDecision.prevent;

    // Links between the legal pages stay in the reader.
    if ((uri.scheme == 'http' || uri.scheme == 'https') &&
        uri.host == Uri.parse(LegalLinks.site).host) {
      return NavigationDecision.navigate;
    }

    // Email, phone and any other site open outside the reader.
    if (uri.scheme == 'mailto' || uri.scheme == 'tel') {
      if (await canLaunchUrl(uri)) await launchUrl(uri);
      return NavigationDecision.prevent;
    }
    if (uri.scheme == 'http' || uri.scheme == 'https') {
      await launchUrl(uri, mode: LaunchMode.externalApplication);
      return NavigationDecision.prevent;
    }
    return NavigationDecision.prevent;
  }

  void _select(LegalDocument doc) {
    if (doc == _doc) return;
    setState(() {
      _doc = doc;
      _loading = true;
      _error = null;
    });
    _controller.loadRequest(Uri.parse(doc.url));
  }

  void _retry() {
    setState(() {
      _loading = true;
      _error = null;
    });
    _controller.loadRequest(Uri.parse(_doc.url));
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;

    return Scaffold(
      backgroundColor: Colors.white,
      appBar: AppBar(
        title: Text(_doc.title),
        bottom: PreferredSize(
          preferredSize: const Size.fromHeight(56),
          child: Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
            child: SegmentedButton<LegalDocument>(
              segments: [
                for (final doc in LegalDocument.values)
                  ButtonSegment(
                    value: doc,
                    label: Text(doc.shortTitle),
                    icon: Icon(doc.icon, size: 16),
                  ),
              ],
              selected: {_doc},
              showSelectedIcon: false,
              onSelectionChanged: (selection) => _select(selection.first),
              style: ButtonStyle(
                visualDensity: VisualDensity.compact,
                textStyle: WidgetStatePropertyAll(
                  Theme.of(context).textTheme.labelMedium?.copyWith(fontWeight: FontWeight.w700),
                ),
              ),
            ),
          ),
        ),
      ),
      body: SafeArea(
        top: false,
        child: _error != null
            ? _ErrorView(onRetry: _retry)
            : Stack(
                children: [
                  WebViewWidget(controller: _controller),
                  if (_loading)
                    Positioned(
                      top: 0,
                      left: 0,
                      right: 0,
                      child: LinearProgressIndicator(
                        minHeight: 2,
                        backgroundColor: scheme.surfaceContainerHighest,
                      ),
                    ),
                ],
              ),
      ),
    );
  }
}

class _ErrorView extends StatelessWidget {
  const _ErrorView({required this.onRetry});

  final VoidCallback onRetry;

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Center(
      child: Padding(
        padding: const EdgeInsets.all(32),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.wifi_off_rounded, size: 44, color: scheme.onSurfaceVariant),
            const SizedBox(height: 16),
            Text(
              "Couldn't load this page",
              style: Theme.of(context).textTheme.titleMedium?.copyWith(fontWeight: FontWeight.w800),
              textAlign: TextAlign.center,
            ),
            const SizedBox(height: 8),
            Text(
              'Check your connection and try again.',
              style: TextStyle(color: scheme.onSurfaceVariant),
              textAlign: TextAlign.center,
            ),
            const SizedBox(height: 20),
            FilledButton.icon(
              onPressed: onRetry,
              icon: const Icon(Icons.refresh_rounded),
              label: const Text('Try again'),
            ),
          ],
        ),
      ),
    );
  }
}
