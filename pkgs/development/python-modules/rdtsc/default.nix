{
  lib,
  buildPythonPackage,
  fetchPypi,
  setuptools,
  stdenv,
}:

buildPythonPackage rec {
  pname = "rdtsc";
  version = "0.2.1";
  pyproject = true;

  src = fetchPypi {
    inherit pname version;
    hash = "sha256-mTqP6ArQDjzKl2/qoKT+mJeOleATq11miu7XiQveTos=";
  };

  build-system = [ setuptools ];

  # Upstream resolves the shared object next to the module through the
  # deprecated pkg_resources, which is a setuptools runtime dependency for a
  # path join. Do the join directly instead.
  postPatch = ''
    substituteInPlace src/rdtsc/__init__.py \
      --replace-fail "import pkg_resources" "import os.path" \
      --replace-fail "pkg_resources.resource_filename('rdtsc', sofile)" \
        "os.path.join(os.path.dirname(__file__), sofile)"
  '';

  # setup.py builds src/rdtsc.c with a bare `cc` call and ignores its exit
  # status, so a build failure only shows up as a missing shared object.
  # pythonImportsCheck below turns that back into a build failure.
  pythonImportsCheck = [ "rdtsc" ];

  # There is no test suite in the sdist.
  doCheck = false;

  meta = {
    description = "Cycle timer wrapping the x86 RDTSC instruction";
    homepage = "https://github.com/Roguelazer/rdtsc";
    license = lib.licenses.isc;
    maintainers = with lib.maintainers; [ kiara ];
    # The extension is a bare `rdtsc` instruction; there is no other backend.
    platforms = lib.platforms.x86;
    broken = stdenv.hostPlatform.isDarwin;
  };
}
