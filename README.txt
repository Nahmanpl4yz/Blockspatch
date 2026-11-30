1. Create a new private repo on github.com, click "uploading an existing file", drag in EVERYTHING from this folder
   (build.sh, Info.plist, Sources, Resources, .github). Commit.
2. If the .github folder did not upload: Add file > Create new file, name it  .github/workflows/build.yml
   and paste the contents of build.yml from this folder.
3. Actions tab > Build Blockspatch > Run workflow. Wait ~3 minutes, download the artifact "Blockspatch-ipa".
