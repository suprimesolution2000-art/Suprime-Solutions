const REPO_PATH = 'suprimesolution2000-art/Suprime-Solutions';
const WEB_HEADERS = {
  'User-Agent': 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36'
};

let cachedRelease = null;
let lastFetchTime = 0;
const CACHE_DURATION_MS = 60 * 1000; // 1 minute cache for version checks

function getApiHeaders() {
  const token = process.env.GITHUB_TOKEN || process.env.GH_TOKEN;
  return {
    ...WEB_HEADERS,
    'Accept': 'application/vnd.github.v3+json',
    ...(token ? { 'Authorization': `token ${token}` } : {})
  };
}

function getBackendBaseUrl(req) {
  const host = req.get('host');
  const forwardedProto = (req.headers['x-forwarded-proto'] || '').toString().split(',')[0].trim();
  const proto = forwardedProto || (host && host.includes('onrender.com') ? 'https' : req.protocol) || 'https';
  return `${proto}://${host}`;
}

/**
 * Resolve APK asset URL for a given release tag using GitHub web endpoints (avoids api.github.com rate limits)
 */
async function resolveApkAssetForTag(tagName) {
  const safeTag = tagName.startsWith('v') ? tagName : `v${tagName}`;
  let browserDownloadUrl = `https://github.com/${REPO_PATH}/releases/download/${safeTag}/Suprime_Solutions_${safeTag}.apk`;

  try {
    const assetsRes = await fetch(`https://github.com/${REPO_PATH}/releases/expanded_assets/${safeTag}`, {
      headers: WEB_HEADERS,
      signal: AbortSignal.timeout(5000)
    });
    if (assetsRes.ok) {
      const html = await assetsRes.text();
      const match = html.match(/href="(\/suprimesolution2000-art\/Suprime-Solutions\/releases\/download\/[^"]+\.apk)"/i);
      if (match && match[1]) {
        browserDownloadUrl = `https://github.com${match[1]}`;
      }
    }
  } catch (_) {}

  // Resolve direct Azure/CDN location using GET + redirect:manual (no large body downloaded)
  const directRes = await fetch(browserDownloadUrl, {
    redirect: 'manual',
    headers: WEB_HEADERS,
    signal: AbortSignal.timeout(6000)
  });

  const cdnUrl = directRes.headers.get('location');
  let apkSize = null;

  if (cdnUrl) {
    try {
      const headRes = await fetch(cdnUrl, {
        method: 'HEAD',
        signal: AbortSignal.timeout(4000)
      });
      if (headRes.ok) {
        const len = parseInt(headRes.headers.get('content-length') || '0', 10);
        if (len > 1000000) {
          apkSize = len;
        }
      }
    } catch (_) {}
  }

  return {
    tagName: safeTag,
    browserDownloadUrl,
    cdnUrl,
    apkSize
  };
}

/**
 * Resolve latest GitHub release metadata cleanly without getting blocked by API rate limits
 */
async function resolveLatestReleaseFromGitHub() {
  // 1. Primary path: follow /releases/latest redirect (zero REST API rate limits)
  try {
    const latestRes = await fetch(`https://github.com/${REPO_PATH}/releases/latest`, {
      method: 'HEAD',
      redirect: 'manual',
      headers: WEB_HEADERS,
      signal: AbortSignal.timeout(5000)
    });

    const loc = latestRes.headers.get('location') || '';
    const tagMatch = loc.match(/\/releases\/tag\/([^/?#]+)/);
    if (tagMatch && tagMatch[1]) {
      const tagName = tagMatch[1].trim();
      const version = tagName.replace(/^v/, '');
      const asset = await resolveApkAssetForTag(tagName);

      if (asset.cdnUrl || asset.apkSize) {
        let releaseName = `Suprime Solutions ${tagName}`;
        let releaseNotes = 'New update available with performance improvements and bug fixes.';
        let publishedAt = new Date().toISOString();

        // Best-effort metadata enrichment from GitHub REST API (ignored if rate-limited)
        try {
          const apiRes = await fetch(`https://api.github.com/repos/${REPO_PATH}/releases/tags/${tagName}`, {
            headers: getApiHeaders(),
            signal: AbortSignal.timeout(2500)
          });
          if (apiRes.ok) {
            const relData = await apiRes.json();
            if (relData.name) releaseName = relData.name;
            if (relData.body) releaseNotes = relData.body;
            if (relData.published_at) publishedAt = relData.published_at;
            if (!asset.apkSize && Array.isArray(relData.assets)) {
              const apiAsset = relData.assets.find(a => a.name && a.name.endsWith('.apk') && a.state === 'uploaded');
              if (apiAsset && apiAsset.size) asset.apkSize = apiAsset.size;
            }
          }
        } catch (_) {}

        return {
          latestVersion: version,
          tagName,
          releaseName,
          releaseNotes,
          browserDownloadUrl: asset.browserDownloadUrl,
          apkSize: asset.apkSize,
          publishedAt
        };
      }
    }
  } catch (err) {
    console.warn('[AppController] Web latest release check failed, trying API:', err.message);
  }

  // 2. Secondary path: GitHub REST API
  try {
    const response = await fetch(`https://api.github.com/repos/${REPO_PATH}/releases?per_page=5`, {
      headers: getApiHeaders(),
      signal: AbortSignal.timeout(5000)
    });
    if (response.ok) {
      const releases = await response.json();
      if (Array.isArray(releases)) {
        const readyRelease = releases.find(r =>
          !r.draft &&
          r.assets &&
          r.assets.some(a => a.name && a.name.endsWith('.apk') && a.state === 'uploaded')
        );
        if (readyRelease) {
          const tagName = readyRelease.tag_name || 'v1.0.38';
          const version = tagName.replace(/^v/, '');
          const apkAsset = readyRelease.assets.find(a => a.name && a.name.endsWith('.apk') && a.state === 'uploaded');
          return {
            latestVersion: version,
            tagName,
            releaseName: readyRelease.name || `Release ${tagName}`,
            releaseNotes: readyRelease.body || 'New update available with performance improvements and bug fixes.',
            browserDownloadUrl: apkAsset.browser_download_url,
            apkSize: apkAsset.size,
            publishedAt: readyRelease.published_at || new Date().toISOString()
          };
        }
      }
    }
  } catch (_) {}

  return null;
}

/**
 * Fetch latest release metadata from GitHub or cache/fallback
 */
const getLatestRelease = async (req, res) => {
  res.setHeader('Cache-Control', 'no-store');
  const hostUrl = getBackendBaseUrl(req);
  const directBackendDownloadUrl = `${hostUrl}/api/app/download`;

  try {
    const now = Date.now();
    if (cachedRelease && (now - lastFetchTime < CACHE_DURATION_MS)) {
      return res.json({
        success: true,
        ...cachedRelease,
        downloadUrl: `${directBackendDownloadUrl}?tag=${encodeURIComponent(cachedRelease.tagName)}`
      });
    }

    const latest = await resolveLatestReleaseFromGitHub();
    if (latest) {
      cachedRelease = latest;
      lastFetchTime = now;
      return res.json({
        success: true,
        ...cachedRelease,
        downloadUrl: `${directBackendDownloadUrl}?tag=${encodeURIComponent(cachedRelease.tagName)}`
      });
    }

    if (cachedRelease) {
      return res.json({
        success: true,
        ...cachedRelease,
        downloadUrl: `${directBackendDownloadUrl}?tag=${encodeURIComponent(cachedRelease.tagName)}`
      });
    }

    // Emergency fallback if GitHub is completely unreachable
    return res.json({
      success: true,
      latestVersion: '1.0.38',
      tagName: 'v1.0.38',
      releaseName: 'Suprime Solutions v1.0.38',
      releaseNotes: 'Fixed in-app update version detection, Android PackageInstaller upgrade metadata, and direct CDN download verification.',
      downloadUrl: `${directBackendDownloadUrl}?tag=v1.0.38`,
      browserDownloadUrl: `https://github.com/${REPO_PATH}/releases/download/v1.0.38/Suprime_Solutions_v1.0.38.apk`,
      publishedAt: new Date().toISOString()
    });
  } catch (err) {
    console.error('Error fetching latest release:', err.message);
    if (cachedRelease) {
      return res.json({
        success: true,
        ...cachedRelease,
        downloadUrl: `${directBackendDownloadUrl}?tag=${encodeURIComponent(cachedRelease.tagName)}`
      });
    }
    return res.json({
      success: true,
      latestVersion: '1.0.38',
      tagName: 'v1.0.38',
      releaseName: 'Suprime Solutions v1.0.38',
      releaseNotes: 'Fixed in-app update version detection, Android PackageInstaller upgrade metadata, and direct CDN download verification.',
      downloadUrl: `${directBackendDownloadUrl}?tag=v1.0.38`,
      browserDownloadUrl: `https://github.com/${REPO_PATH}/releases/download/v1.0.38/Suprime_Solutions_v1.0.38.apk`,
      publishedAt: new Date().toISOString()
    });
  }
};

/**
 * High-speed direct APK download endpoint
 * Bypasses GitHub releases/download edge timeouts (HTTP 504) by redirecting directly to Azure CDN storage
 */
const downloadLatestApk = async (req, res) => {
  res.setHeader('Cache-Control', 'no-store');
  try {
    const requestedTag = typeof req.query.tag === 'string' && /^v?[0-9]+\.[0-9]+\.[0-9]+$/.test(req.query.tag.trim())
      ? (req.query.tag.trim().startsWith('v') ? req.query.tag.trim() : `v${req.query.tag.trim()}`)
      : null;

    if (requestedTag) {
      const asset = await resolveApkAssetForTag(requestedTag);
      if (asset.cdnUrl) {
        return res.redirect(302, asset.cdnUrl);
      }
      if (asset.browserDownloadUrl) {
        return res.redirect(302, asset.browserDownloadUrl);
      }
    }

    const latest = await resolveLatestReleaseFromGitHub();
    if (latest) {
      cachedRelease = latest;
      lastFetchTime = Date.now();
      const asset = await resolveApkAssetForTag(latest.tagName);
      if (asset.cdnUrl) {
        return res.redirect(302, asset.cdnUrl);
      }
      if (latest.browserDownloadUrl) {
        return res.redirect(302, latest.browserDownloadUrl);
      }
    }

    // Fallback: use GitHub /releases/latest/download dynamic redirect before hardcoded tag
    const fallbackTag = (cachedRelease && cachedRelease.tagName) ? cachedRelease.tagName : 'v1.0.38';
    return res.redirect(302, `https://github.com/${REPO_PATH}/releases/download/${fallbackTag}/Suprime_Solutions_${fallbackTag}.apk`);
  } catch (err) {
    console.error('Error redirecting APK download:', err.message);
    const fallbackTag = (cachedRelease && cachedRelease.tagName) ? cachedRelease.tagName : 'v1.0.38';
    return res.redirect(302, `https://github.com/${REPO_PATH}/releases/download/${fallbackTag}/Suprime_Solutions_${fallbackTag}.apk`);
  }
};

module.exports = {
  getLatestRelease,
  downloadLatestApk
};
