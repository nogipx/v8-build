os=win; jobs=4; ext=dll; flags='is_clang=true'

# Chromium's setup_toolchain.py requires SDK 28000 even when VS is installed.
sdk='/c/Program Files (x86)/Windows Kits/10/Include/10.0.28000.0/um/Windows.h'
if [[ ! -f "$sdk" ]]; then
  # Microsoft.WindowsSDK.10.0.28000, winget manifest 10.0.28000.3231.
  curl --retry 3 -fsSL https://download.microsoft.com/download/1212c40d-4d67-46b9-a835-3dd8e9bbfcc4/KIT_BUNDLE_WINDOWSSDK_MEDIACREATION/winsdksetup.exe -o winsdksetup.exe
  echo '4ba2dc07efb5e4804b37c3cf115bdec0d11aa2afd178004dcf8501ccaf74c6d3  winsdksetup.exe' | sha256sum -c -
  MSYS2_ARG_CONV_EXCL='*' ./winsdksetup.exe /q /norestart /features OptionId.DesktopCPPx64 OptionId.DesktopCPPx86
  test -f "$sdk"
fi
