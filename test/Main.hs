module Main (main) where

import Control.Concurrent (forkIO, killThread, newEmptyMVar, putMVar, takeMVar)
import Control.Exception (IOException, SomeException, bracket, displayException, try)
import Control.Monad (forM_, unless, when)
import qualified Crypto.Hash.SHA256 as SHA256
import Data.IORef (modifyIORef', newIORef, readIORef, writeIORef)
import Data.List (isInfixOf, isPrefixOf, sort)
import GHC.Clock (getMonotonicTime)
import qualified Data.ByteString as BS
import qualified Data.Set as Set
import Foldback.Algebra
import Foldback.Error (FoldbackError (..), renderError)
import Foldback.Repository
  ( BackupReceipt (..)
  , Repository
  , Snapshot (..)
  , Verification (..)
  , backup
  , createOrOpenRepository
  , listSnapshots
  , loadCommittedSnapshots
  , manifestDigestPath
  , openRepository
  , snapshotDigest
  , validatePaths
  , verifyRepository
  , writeManifestDigest
  , writeSnapshot
  )
import Foldback.Staging (Staging (..), isStagingLeftover, withStagedFile)
import Foldback.TreeScanner (scanSourceTree)
import Numeric (showHex)
import Properties (propertyTests)
import qualified System.Posix.Files as Posix
import System.Directory
  ( canonicalizePath
  , createDirectory
  , createDirectoryLink
  , createDirectoryIfMissing
  , createFileLink
  , doesDirectoryExist
  , doesFileExist
  , doesPathExist
  , getCurrentDirectory
  , getSymbolicLinkTarget
  , getTemporaryDirectory
  , listDirectory
  , removeFile
  , removePathForcibly
  , renameFile
  , setCurrentDirectory
  )
import System.Environment (lookupEnv, setEnv, unsetEnv)
import System.Info (os)
import System.Exit (ExitCode (..), exitFailure)
import System.FilePath ((</>), takeDirectory, takeFileName)
import System.IO (IOMode (WriteMode), hClose, hPutStr, openTempFile, withBinaryFile)
import System.Process (readProcessWithExitCode)

main :: IO ()
main = do
  outcomes <- traverse runTest tests
  if and outcomes then pure () else exitFailure

tests :: [(String, IO ())]
tests =
  [ ("typed errors and exact CLI output", testTypedErrors)
  , ("scan source tree", testScanSourceTree)
  , ("create-or-open repository writes the stable layout", testCreateOrOpenRepository)
  , ("read open rejects snapshots-only repository without creating layout", testOpenRejectsSnapshotsOnlyRepository)
  , ("both open modes reject unsupported format", testOpenRejectsUnsupportedFormat)
  , ("both open modes reject an empty path", testOpenRejectsEmptyPath)
  , ("read open rejects an incomplete repository layout", testOpenRejectsIncompleteLayout)
  , ("both open modes reject symlinked layout directories", testRejectsSymlinkedLayoutDirectories)
  , ("library backup prepares before repository creation", testLibraryBackupPreparation)
  , ("backup manifest traversal order", testBackupManifestTraversalOrder)
  , ("backup and restore", testBackupAndRestore)
  , ("list and verify", testListAndVerify)
  , ("list and verify many snapshots", testListAndVerifyManySnapshots)
  , ("list and verify residency ignores snapshot count", testListAndVerifyResidencyIgnoresSnapshotCount)
  , ("verify cross-snapshot sizes and later manifests", testVerifyCrossSnapshotFailures)
  , ("detect corruption", testDetectsCorruption)
  , ("detect missing objects", testDetectsMissingObject)
  , ("detect wrong object sizes", testDetectsWrongObjectSize)
  , ("backup trusts content address on dedup hit", testBackupTrustsContentAddressOnDedupHit)
  , ("hard links deduplicate and restore separately", testHardLinksDeduplicateAndRestoreSeparately)
  , ("restore duplicate entries detect corrupt object", testRestoreDuplicateEntriesDetectsCorruptObject)
  , ("restore duplicate entries detect missing object", testRestoreDuplicateEntriesDetectsMissingObject)
  , ("restore duplicate entries detect wrong size", testRestoreDuplicateEntriesDetectsWrongSize)
  , ("reject symlink metadata", testRejectsSymlinkedMetadata)
  , ("reject symlink content objects", testRejectsSymlinkedContentObject)
  , ("reject symlinked snapshot lock", testRejectsSymlinkedSnapshotLock)
  , ("reject symlink source roots", testRejectsSymlinkSourceRoot)
  , ("reject optionlike snapshot name", testRejectsOptionlikeSnapshotName)
  , ("reject invalid snapshot name before repository initialization", testRejectsInvalidSnapshotNameBeforeRepositoryInitialization)
  , ("reject overlong snapshot name before repository initialization", testRejectsOverlongSnapshotName)
  , ("reject optionlike repository value", testRejectsOptionlikeRepositoryValue)
  , ("reject optionlike name value", testRejectsOptionlikeNameValue)
  , ("reject symlink restore targets", testRejectsSymlinkRestoreTarget)
  , ("reject symlink restore target ancestors", testRejectsSymlinkAncestorRestoreTarget)
  , ("reject restore target beneath a regular file", testRejectsRestoreTargetBeneathRegularFile)
  , ("reject empty restore target", testRejectsEmptyRestoreTarget)
  , ("validate empty restore target before repository and snapshot checks", testValidatesEmptyRestoreTargetFirst)
  , ("reject empty repository path", testRejectsEmptyRepositoryPath)
  , ("reject empty backup source", testRejectsEmptyBackupSource)
  , ("reject --name outside backup", testRejectsNameOutsideBackup)
  , ("tolerate foreign metadata files", testToleratesForeignMetadataFiles)
  , ("detect manifest tampering", testDetectsManifestTampering)
  , ("bounds streaming memory", testBoundsStreamingMemory)
  , ("sidecar installed before manifest", testSidecarInstalledBeforeManifest)
  , ("tolerate incomplete snapshot leftovers", testIncompleteSnapshotTolerated)
  , ("tolerate POSIX temp-file leftovers", testPosixTempFileLeftovers)
  , ("interrupted staging leaves recognized leftovers", testInterruptedStagingLeavesRecognizedLeftovers)
  , ("retain committed POSIX-shaped snapshot names", testRetainCommittedPosixShapedSnapshotNames)
  , ("reject unrelated invalid artifacts", testRejectsUnrelatedInvalidArtifacts)
  , ("atomic digest sidecar staging", testDigestSidecarAtomicStaging)
  , ("concurrent same snapshot name", testConcurrentSameSnapshotName)
  , ("concurrent restores to one target", testConcurrentRestores)
  , ("restore preserves lock-named files", testLockName)
  , ("reject symlink traversal order independent", testRejectsSymlinkTraversalOrderIndependent)
  , ("reject incoherent directory trees", testRejectsIncoherentDirectoryTrees)
  , ("validate deep paths and ancestor precedence", testDeepPaths)
  , ("reject interior-NUL snapshot paths", testRejectsInteriorNulSnapshotPaths)
  , ("reject unappliable snapshot paths", testRejectsUnappliableSnapshotPaths)
  , ("reject trailing-slash snapshot paths", testRejectsTrailingSlashSnapshotPaths)
  , ("path validation scales subquadratically", testPathValidationScalesSubquadratically)
  , ("help", testHelp)
  , ("output survives non-representable path bytes", testOutputEncoding)
  , ("property tests", propertyTests)
  ]

runTest :: (String, IO ()) -> IO Bool
runTest (name, action) = do
  result <- try action
  case result of
    Left exception -> do
      putStrLn ("FAIL " <> name <> ": " <> displayException (exception :: SomeException))
      pure False
    Right () -> do
      putStrLn ("PASS " <> name)
      pure True

testTypedErrors :: IO ()
testTypedErrors = withTemporaryDirectory "foldback-typed-errors" $ \sandbox -> do
  let source = sandbox </> "source"
      repository = sandbox </> "repository"
      target = sandbox </> "target"
      fifo = source </> "pipe"
  createDirectory source
  _ <- backup repository (Just "daily") source
  duplicate <- try (backup repository (Just "daily") source) :: IO (Either FoldbackError BackupReceipt)
  assertEqual "duplicate constructor" (Left (SnapshotAlreadyExists "daily")) duplicate
  empty <- try (openRepository "") :: IO (Either FoldbackError Repository)
  case empty of
    Left problem -> assertEqual "empty repository constructor" EmptyRepositoryPath problem
    Right _ -> error "empty repository accepted"
  let examples =
        [ (EmptyRepositoryPath, "repository path cannot be empty")
        , (NotARepository "example", "not a foldback repository: example")
        , (RepositoryLayoutNotDirectory "example", "repository layout directory is not a directory: example")
        , (UnsupportedRepositoryFormat, "unsupported repository format")
        , (EmptySource, "source cannot be empty")
        , (SourceNotDirectory "example", "source is not a directory: example")
        , (RepositoryOverlapsSource, "repository must be outside the source tree")
        , (SnapshotAlreadyExists "example", "snapshot already exists: example")
        , (SnapshotLockNotRegularFile "example", "snapshot lock is not a regular file: example")
        , (InvalidSnapshotName, "snapshot names may contain only letters, digits, '.', '_' and '-'")
        , (SnapshotNameStartsWithDashOrDot, "snapshot names may not begin with '-' or '.'")
        , (EmptyRestoreTarget, "restore target cannot be empty")
        , (RestoreTargetOverlapsRepository, "restore target must be outside the repository")
        , (RestoreTargetNotEmpty "example", "restore target is not empty: example")
        , (RestoreTargetNotDirectory "example", "restore target is not a directory: example")
        , (RestoreTargetUnavailable "example", "restore target is unavailable: example")
        , (UnsupportedFilesystemEntry "example", "unsupported filesystem entry: example")
        , (ConflictingObjectSizes "example", "object has conflicting sizes: example")
        , (InvalidObjectName "example", "invalid object name: example")
        , (ObjectNotRegularFile "example", "object is not a regular file: example")
        , (CorruptObject "example", "corrupt object: example")
        , (MissingObject "example", "missing object: example")
        , (WrongObjectSize "example", "wrong object size: example")
        , (MissingManifestDigest "example", "corrupt snapshot manifest: no integrity digest for example")
        , (CorruptSnapshotManifest "example", "corrupt snapshot manifest: example")
        , (SnapshotDoesNotExist "example", "snapshot does not exist: example")
        , (InvalidSnapshot "example", "invalid snapshot: example")
        , (SnapshotNameMismatch "example", "snapshot name does not match filename: example")
        , (UnsupportedSnapshotFormat, "unsupported snapshot format")
        , (EmptySnapshotName, "invalid empty snapshot name")
        , (SnapshotInvalidDigest, "snapshot contains an invalid digest")
        , (SnapshotNegativeFileSize, "snapshot contains a negative file size")
        , (SnapshotFileCountInconsistent, "snapshot file count is inconsistent")
        , (SnapshotByteCountInconsistent, "snapshot byte count is inconsistent")
        , (SnapshotMissingRootDirectory, "snapshot must begin with its root directory")
        , (UnsafeSnapshotPath "example", "unsafe snapshot path: example")
        , (DuplicateSnapshotPath "example", "duplicate snapshot path: example")
        , (SnapshotPathThroughSymlink "example", "path descends through a symlink: example")
        , (SnapshotPathThroughRegularFile "example", "path descends through a regular file: example")
        , (SnapshotMissingParentDirectory "example", "missing parent directory: example")
        ]
  forM_ examples $ \(problem, expected) -> do
    assertEqual "rendered error" expected (renderError problem)
    assertEqual "exception display" expected (displayException problem)
  let check args expected = do
        result <- readProcessWithExitCode "foldback" args ""
        assertEqual "exact subprocess result" (ExitFailure 1, "", expected <> "\n") result
  check ["backup", source, "--repo", repository, "--name", "daily"] "snapshot already exists: daily"
  check ["restore", "missing", target, "--repo", repository] "snapshot does not exist: missing"
  forM_ [ (["list", "--repo", ""], "--repo cannot be empty")
        , (["list"], "--repo is required")
        , (["list", "--repo"], "--repo requires a value")
        , (["list", "--repo", "a", "--repo", "b"], "--repo may only be supplied once")
        , (["list", "--name", "x"], "--name is only valid for backup")
        , (["backup"], "backup requires one SOURCE")
        , (["backup", "a", "b", "--repo", repository], "backup accepts only one SOURCE")
        , (["restore"], "restore requires SNAPSHOT and TARGET")
        , (["restore", "only-one", "--repo", repository], "restore requires SNAPSHOT and TARGET")
        , (["restore", "a", "b", "c", "--repo", repository], "restore accepts only SNAPSHOT and TARGET")
        , (["list", "--unknown"], "unknown option: --unknown")
        ] $ \(args, expected) -> check args expected
  Posix.createNamedPipe fifo Posix.ownerReadMode
  scanner <- try (scanSourceTree source (\_ -> error "unexpected file")) :: IO (Either FoldbackError Summary)
  assertEqual "scanner constructor" (Left (UnsupportedFilesystemEntry fifo)) scanner
  let missing = sandbox </> "missing"
  osError <- try (scanSourceTree missing (\_ -> error "unexpected file")) :: IO (Either IOException Summary)
  case osError of
    Left _ -> pure ()
    Right _ -> error "missing source should raise an IOException"
  let blocked = sandbox </> "blocked"
  writeFile blocked "file"
  ioResult <- try (createOrOpenRepository (blocked </> "repo")) :: IO (Either IOException Repository)
  case ioResult of
    Left problem -> check ["backup", source, "--repo", blocked </> "repo"] (displayException problem)
    Right _ -> error "expected operating system error"

testLibraryBackupPreparation :: IO ()
testLibraryBackupPreparation = withTemporaryDirectory "foldback-library-backup" $ \sandbox -> do
  let repositoryPath = sandbox </> "repository"
      source = sandbox </> "source"
  createDirectory source
  forM_ [(Just "-bad", source), (Nothing, sandbox </> "missing")] $ \(name, path) -> do
    result <- try (backup repositoryPath name path) :: IO (Either FoldbackError BackupReceipt)
    case result of
      Left _ -> pure ()
      Right _ -> fail "invalid backup request was accepted"
    exists <- doesPathExist repositoryPath
    assertEqual "invalid request does not initialize repository" False exists
  writeFile (source </> "file") "hello"
  receipt <- backup repositoryPath (Just "first") source
  assertEqual "backup receipt" (BackupReceipt "first" 1 5) receipt
  existsAfter <- doesDirectoryExist repositoryPath
  assertEqual "backup initializes repository" True existsAfter

testCreateOrOpenRepository :: IO ()
testCreateOrOpenRepository = withTemporaryDirectory "foldback-create-open-test" $ \sandbox -> do
  let repositoryPath = sandbox </> "repository"
  repository <- createOrOpenRepository repositoryPath
  format <- readFile (repositoryPath </> "FORMAT")
  assertEqual "create-or-open writes the existing repository format marker" "foldback 1\n" format
  objectsExist <- doesDirectoryExist (repositoryPath </> "objects")
  snapshotsExist <- doesDirectoryExist (repositoryPath </> "snapshots")
  assertEqual "create-or-open creates the objects directory" True objectsExist
  assertEqual "create-or-open creates the snapshots directory" True snapshotsExist

  openedRepository <- openRepository repositoryPath
  snapshots <- loadCommittedSnapshots openedRepository
  assertEqual "a newly opened repository has no snapshots" [] snapshots
  -- Use the value returned by the create open too, proving both open paths
  -- produce the same handle accepted by repository operations.
  createdSnapshots <- loadCommittedSnapshots repository
  assertEqual "the create open returns an operational repository handle" [] createdSnapshots

testOpenRejectsSnapshotsOnlyRepository :: IO ()
testOpenRejectsSnapshotsOnlyRepository = withTemporaryDirectory "foldback-snapshots-only-test" $ \sandbox -> do
  let repositoryPath = sandbox </> "repository"
  createDirectory repositoryPath
  createDirectory (repositoryPath </> "snapshots")
  writeFile (repositoryPath </> "snapshots" </> "unopened") "snapshot data"

  openResult <- try (openRepository repositoryPath) :: IO (Either FoldbackError Repository)
  case openResult of
    Left exception ->
      assertBool
        "read open reports a directory without FORMAT as not a repository"
        ("not a foldback repository:" `isInfixOf` displayException exception)
    Right _ -> error "read open accepted a snapshots-only directory"

  formatExists <- doesFileExist (repositoryPath </> "FORMAT")
  objectsExist <- doesDirectoryExist (repositoryPath </> "objects")
  assertEqual "read open does not add a format marker" False formatExists
  assertEqual "read open does not create the objects directory" False objectsExist

testOpenRejectsUnsupportedFormat :: IO ()
testOpenRejectsUnsupportedFormat = withTemporaryDirectory "foldback-unsupported-format-test" $ \sandbox -> do
  let repositoryPath = sandbox </> "repository"
  createDirectory repositoryPath
  writeFile (repositoryPath </> "FORMAT") "foldback 2\n"

  assertRepositoryOpenFails
    "create-or-open rejects an unsupported marker"
    "unsupported repository format"
    (createOrOpenRepository repositoryPath)
  assertRepositoryOpenFails
    "read open rejects an unsupported marker"
    "unsupported repository format"
    (openRepository repositoryPath)
  marker <- readFile (repositoryPath </> "FORMAT")
  assertEqual "unsupported marker remains unchanged" "foldback 2\n" marker

testOpenRejectsIncompleteLayout :: IO ()
testOpenRejectsIncompleteLayout = withTemporaryDirectory "foldback-incomplete-layout-test" $ \sandbox -> do
  let layouts =
        [ ("missing snapshots and objects", [])
        , ("missing objects", [("snapshots", True)])
        , ("missing snapshots", [("objects", True)])
        , ("snapshots is a file", [("snapshots", False), ("objects", True)])
        , ("objects is a file", [("snapshots", True), ("objects", False)])
        ]
  forM_ (zip [0 :: Int ..] layouts) $ \(index, (label, entries)) -> do
    let repositoryPath = sandbox </> ("repository-" <> show index)
    createDirectory repositoryPath
    writeFile (repositoryPath </> "FORMAT") "foldback 1\n"
    forM_ entries $ \(name, isDirectory) ->
      if isDirectory
        then createDirectory (repositoryPath </> name)
        else writeFile (repositoryPath </> name) ""
    let expected = case filter (\(_, isDirectoryEntry) -> not isDirectoryEntry) entries of
          [(badName, _)] -> "repository layout directory is not a directory: " <> repositoryPath </> badName
          _ -> "not a foldback repository: " <> repositoryPath
    assertRepositoryOpenFails
      ("read open rejects a repository with " <> label)
      expected
      (openRepository repositoryPath)

testRejectsSymlinkedLayoutDirectories :: IO ()
testRejectsSymlinkedLayoutDirectories = withTemporaryDirectory "foldback-symlinked-layout-test" $ \sandbox -> do
  let outside = sandbox </> "outside"
  createDirectory outside
  forM_ (zip [0 :: Int ..] ["objects", "snapshots"]) $ \(index, linked) -> do
    let repositoryPath = sandbox </> ("repository-" <> show index)
        other = if linked == "objects" then "snapshots" else "objects"
        expected = "repository layout directory is not a directory: " <> repositoryPath </> linked
    createDirectory repositoryPath
    writeFile (repositoryPath </> "FORMAT") "foldback 1\n"
    createDirectoryLink outside (repositoryPath </> linked)
    createDirectory (repositoryPath </> other)
    assertRepositoryOpenFails
      ("read open rejects a symlinked " <> linked <> " directory")
      expected
      (openRepository repositoryPath)
    assertRepositoryOpenFails
      ("create-or-open rejects a symlinked " <> linked <> " directory")
      expected
      (createOrOpenRepository repositoryPath)
    listResult <- runExecutable ["list", "--repo", repositoryPath]
    assertLeftContaining
      ("list refuses a repository with a symlinked " <> linked <> " directory")
      expected
      listResult

  let source = sandbox </> "source"
      repositoryPath = sandbox </> "repository"
  createDirectory source
  writeFile (source </> "a.txt") "data"
  _ <- runExecutable ["backup", source, "--repo", repositoryPath, "--name", "s1"]
  createDirectoryLink repositoryPath (sandbox </> "repository-link")
  linkedRootResult <- runExecutable ["restore", "s1", sandbox </> "restored", "--repo", sandbox </> "repository-link"]
  assertRightContaining "a symlinked repository root path still opens" "restored s1" linkedRootResult

testOpenRejectsEmptyPath :: IO ()
testOpenRejectsEmptyPath = do
  assertRepositoryOpenFails
    "create-or-open rejects an empty repository path"
    "repository path cannot be empty"
    (createOrOpenRepository "")
  assertRepositoryOpenFails
    "read open rejects an empty repository path"
    "repository path cannot be empty"
    (openRepository "")

testScanSourceTree :: IO ()
testScanSourceTree = withTemporaryDirectory "foldback-scanner" $ \source -> do
  createDirectory (source </> "docs")
  createDirectory (source </> "empty")
  writeFile (source </> "docs" </> "guide.txt") "hello"
  writeFile (source </> "copy") "hello"
  writeFile (source </> "z") "bye"
  createFileLink "docs/guide.txt" (source </> "latest")
  calls <- newIORef []
  summary <- scanSourceTree source $ \path -> do
    modifyIORef' calls (<> [path])
    content <- readFile path
    case content of
      "hello" -> pure (Digest "abc", 5)
      "bye" -> pure (Digest "xyz", 3)
      _ -> fail "unexpected file content"
  assertEqual "sorted traversal and accounting"
    (Summary
      [ Directory "."
      , RegularFile "copy" (Digest "abc") 5
      , Directory "docs"
      , RegularFile "docs/guide.txt" (Digest "abc") 5
      , Directory "empty"
      , SymbolicLink "latest" "docs/guide.txt"
      , RegularFile "z" (Digest "xyz") 3
      ] 3 13 (Set.fromList [Digest "abc", Digest "xyz"]))
    summary
  paths <- readIORef calls
  assertEqual "each regular file is ingested in traversal order"
    [source </> "copy", source </> "docs" </> "guide.txt", source </> "z"] paths

testBackupManifestTraversalOrder :: IO ()
testBackupManifestTraversalOrder = withTemporaryDirectory "foldback-traversal" $ \sandbox -> do
  let source = sandbox </> "source"
      repositoryPath = sandbox </> "repository"
  createDirectory source
  createDirectory (source </> "b")
  createDirectory (source </> "a")
  writeFile (source </> "b" </> "copy") "hello"
  writeFile (source </> "a" </> "file") "hello"
  createFileLink "b/copy" (source </> "c")
  _ <- backup repositoryPath (Just "first") source
  repository <- openRepository repositoryPath
  snapshots <- loadCommittedSnapshots repository
  case snapshots of
    [("first", snapshot)] -> do
      let digest = Digest "2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824"
      assertEqual "sorted pre-order manifest"
        [Directory ".", Directory "a", RegularFile "a/file" digest 5, Directory "b", RegularFile "b/copy" digest 5, SymbolicLink "c" "b/copy"]
        (snapshotEntries snapshot)
      assertEqual "file count" 2 (snapshotFileCount snapshot)
      assertEqual "total bytes" 10 (snapshotTotalBytes snapshot)
    _ -> fail "expected one committed snapshot"

testBackupAndRestore :: IO ()
testBackupAndRestore = withTemporaryDirectory "foldback-test" $ \sandbox -> do
  let source = sandbox </> "source"
      repository = sandbox </> "repository"
      restored = sandbox </> "restored"
  createDirectory source
  createDirectory (source </> "docs")
  writeFile (source </> "hello.txt") "hello"
  writeFile (source </> "docs" </> "copy.txt") "hello"
  createFileLink "docs/copy.txt" (source </> "latest")

  backupResult <- runExecutable ["backup", source, "--repo", repository, "--name", "first"]
  assertEqual
    "backup reports the committed snapshot"
    (Right "snapshot first: 2 files, 10 bytes\n")
    backupResult

  restoreResult <- runExecutable ["restore", "first", restored, "--repo", repository]
  assertEqual "restore reports its target" (Right ("restored first to " <> restored <> "\n")) restoreResult
  restoredHello <- readFile (restored </> "hello.txt")
  restoredCopy <- readFile (restored </> "docs" </> "copy.txt")
  restoredLink <- getSymbolicLinkTarget (restored </> "latest")
  assertEqual "restored first file content" "hello" restoredHello
  assertEqual "restored duplicate file content" "hello" restoredCopy
  assertEqual "restored symlink target" "docs/copy.txt" restoredLink

  let restoredSlashed = sandbox </> "restored-slashed" <> "/"
  restoreSlashedResult <- runExecutable ["restore", "first", restoredSlashed, "--repo", repository]
  assertEqual "restore reports its slashed target" (Right ("restored first to " <> restoredSlashed <> "\n")) restoreSlashedResult
  restoredSlashedHello <- readFile (sandbox </> "restored-slashed" </> "hello.txt")
  assertEqual "restored file content from slash-suffixed target" "hello" restoredSlashedHello

testListAndVerify :: IO ()
testListAndVerify = withTemporaryDirectory "foldback-list-test" $ \sandbox -> do
  let source = sandbox </> "source"
      repository = sandbox </> "repository"
  createDirectory source
  writeFile (source </> "one.txt") "same"
  writeFile (source </> "two.txt") "same"
  _ <- runExecutable ["backup", source, "--repo", repository, "--name", "first"]
  writeFile (source </> "two.txt") "changed"
  _ <- runExecutable ["backup", source, "--repo", repository, "--name", "second"]

  listResult <- runExecutable ["list", "--repo", repository]
  assertEqual
    "list shows stable snapshot summaries"
    (Right "first\t2 files\t8 bytes\nsecond\t2 files\t11 bytes\n")
    listResult

  verifyResult <- runExecutable ["verify", "--repo", repository]
  assertEqual
    "verify reports snapshots and unique content objects"
    (Right "verified 2 snapshots, 2 objects\n")
    verifyResult

testListAndVerifyManySnapshots :: IO ()
testListAndVerifyManySnapshots = withTemporaryDirectory "foldback-many-snapshots-test" $ \sandbox -> do
  let source = sandbox </> "source"
      repository = sandbox </> "repository"
      snapshotCount = 300 :: Int
      descriptorLimit = 256
      lastSnapshotName = "s" <> zeroPad 3 (snapshotCount - 1)
  createDirectory source
  writeFile (source </> "data.txt") "data"
  firstBackup <- runExecutable ["backup", source, "--repo", repository, "--name", "s000"]
  assertEqual "many-snapshot fixture starts with one snapshot" (Right "snapshot s000: 1 file, 4 bytes\n") firstBackup

  template <- readFile (repository </> "snapshots" </> "s000")
  length template `seq` forM_ [1 .. snapshotCount - 1] (writeSnapshotFixture repository template)

  listResult <- runExecutableWithDescriptorLimit descriptorLimit ["list", "--repo", repository]
  verifyResult <- runExecutableWithDescriptorLimit descriptorLimit ["verify", "--repo", repository]
  case listResult of
    Right output -> assertBool "list handles many snapshots within the descriptor limit" ((lastSnapshotName <> "\t1 files\t4 bytes\n") `isInfixOf` output)
    Left message -> error ("list handles many snapshots within the descriptor limit: " <> message)

  assertEqual
    "verify handles many snapshots within the descriptor limit"
    (Right ("verified " <> show snapshotCount <> " snapshots, 1 objects\n"))
    verifyResult
 where
  writeSnapshotFixture repository template number = do
    let name = "s" <> zeroPad 3 number
        manifestPath = repository </> "snapshots" </> name
        sidecarPath = repository </> "snapshots" </> ("." <> name <> ".digest")
        needle = "snapshotName = \"s000\""
        replacement = "snapshotName = \"" <> name <> "\""
        manifest = replaceFirst needle replacement template
        digest = sha256Hex manifest
    length manifest `seq` writeFile manifestPath manifest
    BS.writeFile sidecarPath (BS.pack (map (fromIntegral . fromEnum) (digest <> "\n")))

  zeroPad width number = replicate (width - length digits) '0' <> digits
   where
    digits = show number

  replaceFirst needle replacement content = case breakOnFirst needle content of
    Nothing -> error ("many-snapshot fixture could not find " <> show needle)
    Just (before, after) -> before <> replacement <> after

-- Peak residency of the executable for one command, from GHC's RTS report.
measureResidency :: [String] -> IO Int
measureResidency arguments = do
  (_, _, statistics) <- readProcessWithExitCode "foldback" (arguments <> ["+RTS", "-s"]) ""
  case [line | line <- lines statistics, "maximum residency" `isInfixOf` line] of
    (line : _) -> case words line of
      (number : _) -> pure (read (filter (/= ',') number))
      [] -> error ("no residency figure in RTS statistics: " <> line)
    [] -> error ("the executable did not report RTS statistics; is -rtsopts enabled? output: " <> statistics)

-- List and verify must release each manifest's entries once that snapshot is
-- summarised or tallied. Snapshot size and the unique object set stay fixed,
-- so peak residency must not follow the snapshot count.
testListAndVerifyResidencyIgnoresSnapshotCount :: IO ()
testListAndVerifyResidencyIgnoresSnapshotCount = withTemporaryDirectory "foldback-snapshot-residency-test" $ \sandbox -> do
  let fewSnapshots = 4
      manySnapshots = 32
  few <- residencies (sandbox </> "few") fewSnapshots
  many <- residencies (sandbox </> "many") manySnapshots
  forM_
    (zip3 ["list", "verify"] few many)
    (\(command, small, large) ->
      assertBool
        ( command <> " peak residency grew from " <> show small <> " to " <> show large
            <> " bytes for " <> show fewSnapshots <> " -> " <> show manySnapshots <> " snapshots"
        )
        (large * 2 < small * 3))
 where
  entryCount = 1000 :: Int
  objectContents = ["object " <> show index | index <- [1 .. 8 :: Int]]

  residencies repositoryPath snapshotCount = do
    repository <- createOrOpenRepository repositoryPath
    let objectDigests = map sha256Hex objectContents
    forM_ (zip objectDigests objectContents) $ \(digest, content) ->
      writeFile (repositoryPath </> "objects" </> digest) content
    forM_ [1 .. snapshotCount :: Int] (writeFixture repositoryPath (cycle (zip objectDigests objectContents)))
    infos <- listSnapshots repository
    assertEqual "residency fixture lists every snapshot" snapshotCount (length infos)
    verification <- verifyRepository repository
    assertEqual "residency fixture verifies" (Verification snapshotCount (length objectContents)) verification
    listResidency <- measureResidency ["list", "--repo", repositoryPath]
    verifyResidency <- measureResidency ["verify", "--repo", repositoryPath]
    pure [listResidency, verifyResidency]

  writeFixture repositoryPath objectCycle number = do
    let name = "s" <> show number
        files =
          [ RegularFile ("payload/file-" <> show index) (Digest digest) (fromIntegral (length content))
          | (index, (digest, content)) <- zip [1 .. entryCount] objectCycle
          ]
        snapshot =
          Snapshot
            { snapshotFormat = 1
            , snapshotName = name
            , snapshotCreatedAt = 1
            , snapshotEntries = Directory "." : Directory "payload" : files
            , snapshotFileCount = entryCount
            , snapshotTotalBytes = sum [size | RegularFile _ _ size <- files]
            }
        manifestPath = repositoryPath </> "snapshots" </> name
    writeSnapshot manifestPath snapshot
    writeManifestDigest manifestPath (snapshotDigest snapshot)

-- Size conflicts only exist between snapshots, and a bad manifest late in
-- name order must still fail list and verify before any object is checked.
testVerifyCrossSnapshotFailures :: IO ()
testVerifyCrossSnapshotFailures = withTemporaryDirectory "foldback-cross-snapshot-test" $ \sandbox -> do
  let repositoryPath = sandbox </> "repository"
      content = "shared"
      digest = sha256Hex content
  _ <- createOrOpenRepository repositoryPath
  writeFile (repositoryPath </> "objects" </> digest) content
  writeFixture repositoryPath "a" digest 6
  writeFixture repositoryPath "b" digest 6

  sharedVerify <- runExecutable ["verify", "--repo", repositoryPath]
  assertEqual "snapshots sharing one object verify it once" (Right "verified 2 snapshots, 1 objects\n") sharedVerify
  sharedList <- runExecutable ["list", "--repo", repositoryPath]
  assertEqual "list keeps sorted snapshot order" (Right "a\t1 files\t6 bytes\nb\t1 files\t6 bytes\n") sharedList

  writeFixture repositoryPath "c" digest 7
  conflictVerify <- runExecutable ["verify", "--repo", repositoryPath]
  assertLeftContaining "verify detects sizes that disagree across snapshots" ("object has conflicting sizes: " <> digest) conflictVerify

  -- A corrupt object and a later corrupt manifest: manifest loading still
  -- precedes object checks, so the manifest failure is reported first.
  writeFile (repositoryPath </> "objects" </> digest) "tampered"
  writeFixture repositoryPath "d" digest 6
  appendFile (repositoryPath </> "snapshots" </> "d") " "
  laterManifestVerify <- runExecutable ["verify", "--repo", repositoryPath]
  assertLeftContaining "verify fails on an invalid later manifest first" "corrupt snapshot manifest: d" laterManifestVerify
  laterManifestList <- runExecutable ["list", "--repo", repositoryPath]
  assertLeftContaining "list fails on an invalid later manifest" "corrupt snapshot manifest: d" laterManifestList
 where
  writeFixture repositoryPath name digest size = do
    let snapshot =
          Snapshot
            { snapshotFormat = 1
            , snapshotName = name
            , snapshotCreatedAt = 1
            , snapshotEntries = [Directory ".", RegularFile "file" (Digest digest) size]
            , snapshotFileCount = 1
            , snapshotTotalBytes = size
            }
        manifestPath = repositoryPath </> "snapshots" </> name
    writeSnapshot manifestPath snapshot
    writeManifestDigest manifestPath (snapshotDigest snapshot)

testDetectsCorruption :: IO ()
testDetectsCorruption = withTemporaryDirectory "foldback-corruption-test" $ \sandbox -> do
  let source = sandbox </> "source"
      repository = sandbox </> "repository"
  createDirectory source
  writeFile (source </> "valuable.txt") "intact"
  _ <- runExecutable ["backup", source, "--repo", repository, "--name", "before"]
  objectNames <- listDirectory (repository </> "objects")
  case objectNames of
    [objectName] -> writeFile (repository </> "objects" </> objectName) "damaged"
    _ -> error "worked example should produce exactly one object"

  verifyResult <- runExecutable ["verify", "--repo", repository]
  assertLeftContaining "verify identifies a corrupt content object" "corrupt object:" verifyResult

testDetectsMissingObject :: IO ()
testDetectsMissingObject = withTemporaryDirectory "foldback-missing-object-test" $ \sandbox -> do
  let source = sandbox </> "source"
      repository = sandbox </> "repository"
  createDirectory source
  writeFile (source </> "kept.txt") "kept"
  writeFile (source </> "lost.txt") "lost"
  _ <- runExecutable ["backup", source, "--repo", repository, "--name", "before"]
  let lostName = sha256Hex "lost"
  removeFile (repository </> "objects" </> lostName)

  verifyResult <- runExecutable ["verify", "--repo", repository]
  assertLeftContaining "verify identifies a missing content object" ("missing object: " <> lostName) verifyResult

testDetectsWrongObjectSize :: IO ()
testDetectsWrongObjectSize = withTemporaryDirectory "foldback-wrong-size-test" $ \sandbox -> do
  let source = sandbox </> "source"
      repository = sandbox </> "repository"
  createDirectory source
  _ <- runExecutable ["backup", source, "--repo", repository, "--name", "empty"]
  -- The object is placed by hand so no other snapshot records its true size,
  -- which would trip the conflicting-sizes check first.
  let objectName = sha256Hex "intact"
  writeFile (repository </> "objects" </> objectName) "intact"
  let misSizedSnapshot =
        Snapshot
          { snapshotFormat = 1
          , snapshotName = "mis-sized"
          , snapshotCreatedAt = 1234567890
          , snapshotFileCount = 1
          , snapshotTotalBytes = 7
          , snapshotEntries =
              [ Directory "."
              , RegularFile "valuable.txt" (Digest objectName) 7
              ]
          }
      manifestPath = repository </> "snapshots" </> "mis-sized"
  writeSnapshot manifestPath misSizedSnapshot
  writeManifestDigest manifestPath (snapshotDigest misSizedSnapshot)

  verifyResult <- runExecutable ["verify", "--repo", repository]
  assertLeftContaining "verify identifies a wrongly sized content object" ("wrong object size: " <> objectName) verifyResult

testBackupTrustsContentAddressOnDedupHit :: IO ()
testBackupTrustsContentAddressOnDedupHit = withTemporaryDirectory "foldback-dedup-trust-test" $ \sandbox -> do
  let firstSource = sandbox </> "first-source"
      secondSource = sandbox </> "second-source"
      repository = sandbox </> "repository"
  createDirectory firstSource
  createDirectory secondSource
  writeFile (firstSource </> "payload.txt") "identical-body"
  writeFile (secondSource </> "payload.txt") "identical-body"
  firstBackup <- runExecutable ["backup", firstSource, "--repo", repository, "--name", "first"]
  assertEqual "first backup stores the object" (Right "snapshot first: 1 file, 14 bytes\n") firstBackup

  objectNames <- filter (not . isPrefixOf ".") <$> listDirectory (repository </> "objects")
  objectName <- case objectNames of
    [name] -> pure name
    _ -> error "fixture should produce exactly one object"
  writeFile (repository </> "objects" </> objectName) "damaged-not-matching-the-digest"

  secondBackup <- runExecutable ["backup", secondSource, "--repo", repository, "--name", "second"]
  assertEqual
    "dedup hit trusts the content-addressed name and does not re-hash the stored object"
    (Right "snapshot second: 1 file, 14 bytes\n")
    secondBackup

  remaining <- filter (not . isPrefixOf ".") <$> listDirectory (repository </> "objects")
  assertEqual "still exactly one stored object after the dedup hit" [objectName] remaining
  secondExists <- doesPathExist (repository </> "snapshots" </> "second")
  assertEqual "second snapshot was committed" True secondExists

  verifyResult <- runExecutable ["verify", "--repo", repository]
  assertLeftContaining "verify still reports the corrupt stored object" ("corrupt object: " <> objectName) verifyResult

testHardLinksDeduplicateAndRestoreSeparately :: IO ()
testHardLinksDeduplicateAndRestoreSeparately = withTemporaryDirectory "foldback-hardlink-dedup-test" $ \sandbox -> do
  let source = sandbox </> "source"
      repository = sandbox </> "repository"
      restored = sandbox </> "restored"
  createDirectory source
  writeFile (source </> "original.txt") "shared-payload"
  Posix.createLink (source </> "original.txt") (source </> "linked.txt")

  backupResult <- runExecutable ["backup", source, "--repo", repository, "--name", "links"]
  assertEqual "backup records hard links as separate entries" (Right "snapshot links: 2 files, 28 bytes\n") backupResult
  objectNames <- filter (not . isPrefixOf ".") <$> listDirectory (repository </> "objects")
  assertEqual "hard-linked content is stored once" (1 :: Int) (length objectNames)

  restoreResult <- runExecutable ["restore", "links", restored, "--repo", repository]
  assertRightContaining "restore of hard-linked entries succeeds" "restored links" restoreResult
  original <- readFile (restored </> "original.txt")
  linked <- readFile (restored </> "linked.txt")
  assertEqual "restored original content" "shared-payload" original
  assertEqual "restored linked content" "shared-payload" linked
  originalStatus <- Posix.getFileStatus (restored </> "original.txt")
  linkedStatus <- Posix.getFileStatus (restored </> "linked.txt")
  assertBool "restored entries are separate files, not hard links" (Posix.fileID originalStatus /= Posix.fileID linkedStatus)

testRestoreDuplicateEntriesDetectsCorruptObject :: IO ()
testRestoreDuplicateEntriesDetectsCorruptObject = withTemporaryDirectory "foldback-restore-dup-corrupt-test" $ \sandbox -> do
  let source = sandbox </> "source"
      repository = sandbox </> "repository"
      restored = sandbox </> "restored"
  createDirectory source
  writeFile (source </> "a.txt") "shared"
  writeFile (source </> "b.txt") "shared"
  _ <- runExecutable ["backup", source, "--repo", repository, "--name", "dups"]
  objectNames <- filter (not . isPrefixOf ".") <$> listDirectory (repository </> "objects")
  objectName <- case objectNames of
    [name] -> pure name
    _ -> error "fixture should produce exactly one object"
  writeFile (repository </> "objects" </> objectName) "damaged"

  restoreResult <- runExecutable ["restore", "dups", restored, "--repo", repository]
  assertLeftContaining
    "restore reports a corrupt object for duplicate entries"
    ("corrupt object: " <> objectName)
    restoreResult

testRestoreDuplicateEntriesDetectsMissingObject :: IO ()
testRestoreDuplicateEntriesDetectsMissingObject = withTemporaryDirectory "foldback-restore-dup-missing-test" $ \sandbox -> do
  let source = sandbox </> "source"
      repository = sandbox </> "repository"
      restored = sandbox </> "restored"
  createDirectory source
  writeFile (source </> "a.txt") "shared"
  writeFile (source </> "b.txt") "shared"
  _ <- runExecutable ["backup", source, "--repo", repository, "--name", "dups"]
  objectNames <- filter (not . isPrefixOf ".") <$> listDirectory (repository </> "objects")
  objectName <- case objectNames of
    [name] -> pure name
    _ -> error "fixture should produce exactly one object"
  removeFile (repository </> "objects" </> objectName)

  restoreResult <- runExecutable ["restore", "dups", restored, "--repo", repository]
  assertLeftContaining
    "restore reports a missing object for duplicate entries"
    ("missing object: " <> objectName)
    restoreResult

testRestoreDuplicateEntriesDetectsWrongSize :: IO ()
testRestoreDuplicateEntriesDetectsWrongSize = withTemporaryDirectory "foldback-restore-dup-size-test" $ \sandbox -> do
  let source = sandbox </> "source"
      repository = sandbox </> "repository"
      restored = sandbox </> "restored"
  createDirectory source
  writeFile (source </> "a.txt") "shared"
  writeFile (source </> "b.txt") "shared"
  _ <- runExecutable ["backup", source, "--repo", repository, "--name", "dups"]

  let manifestPath = repository </> "snapshots" </> "dups"
  content <- readFile manifestPath
  length content `seq` pure ()
  let snapshot = read content :: Snapshot
      bumpEntry (RegularFile "b.txt" digest size) = RegularFile "b.txt" digest (size + 1)
      bumpEntry entry = entry
      tweaked =
        snapshot
          { snapshotEntries = map bumpEntry (snapshotEntries snapshot)
          , snapshotTotalBytes = snapshotTotalBytes snapshot + 1
          }
  removeFile manifestPath
  removeFile (manifestDigestPath manifestPath)
  writeSnapshot manifestPath tweaked
  writeManifestDigest manifestPath (snapshotDigest tweaked)

  objectNames <- filter (not . isPrefixOf ".") <$> listDirectory (repository </> "objects")
  objectName <- case objectNames of
    [name] -> pure name
    _ -> error "fixture should produce exactly one object"

  restoreResult <- runExecutable ["restore", "dups", restored, "--repo", repository]
  assertLeftContaining
    "restore still size-checks each duplicate entry"
    ("wrong object size: " <> objectName)
    restoreResult
  restoredA <- readFile (restored </> "a.txt")
  assertEqual "the first duplicate entry is restored before the size mismatch" "shared" restoredA
  missingB <- doesPathExist (restored </> "b.txt")
  assertEqual "the mismatched entry is not restored" False missingB

testRejectsSymlinkedMetadata :: IO ()
testRejectsSymlinkedMetadata = forM_ ["manifest", "digest", "format"] $ \artifact ->
  forM_ ["external", "internal", "dangling"] $ \linkKind ->
    withTemporaryDirectory "foldback-symlink-metadata" $ \sandbox -> do
      let source = sandbox </> "source"
          repository = sandbox </> "repository"
          target = sandbox </> "restored"
          manifest = repository </> "snapshots" </> "first"
          path = case artifact of
            "manifest" -> manifest
            "digest" -> manifestDigestPath manifest
            _ -> repository </> "FORMAT"
          copy = if linkKind == "internal" then repository </> "copy" else sandbox </> "copy"
          message = case artifact of
            "manifest" -> "snapshot manifest is not a regular file: first"
            "digest" -> "snapshot digest is not a regular file: first"
            _ -> "repository format marker is not a regular file"
      createDirectory source
      writeFile (source </> "payload") "payload"
      initial <- runExecutable ["backup", source, "--repo", repository, "--name", "first"]
      assertBool "fixture backup succeeds" (either (const False) (const True) initial)
      renameFile path copy
      when (linkKind == "dangling") (removeFile copy)
      createFileLink copy path
      let commands = [["verify", "--repo", repository], ["list", "--repo", repository], ["restore", "first", target, "--repo", repository]]
          allCommands = if artifact == "format" then commands <> [["backup", source, "--repo", repository, "--name", "second"]] else commands
      forM_ allCommands $ \args -> do
        result <- runExecutable args
        assertLeftContaining (artifact <> " " <> linkKind <> " " <> show args) message result
      restored <- doesPathExist target
      assertEqual "restore creates no target" False restored

testRejectsSymlinkedContentObject :: IO ()
testRejectsSymlinkedContentObject = withTemporaryDirectory "foldback-symlink-object-test" $ \sandbox -> do
  let source = sandbox </> "source"
      repository = sandbox </> "repository"
      external = sandbox </> "external-object"
      restored = sandbox </> "restored"
  createDirectory source
  writeFile (source </> "payload.txt") "object symlink payload"
  _ <- runExecutable ["backup", source, "--repo", repository, "--name", "first"]

  objectNames <- filter (not . isPrefixOf ".") <$> listDirectory (repository </> "objects")
  objectName <- case objectNames of
    [name] -> pure name
    _ -> error "fixture should produce exactly one object"

  let objectPath = repository </> "objects" </> objectName
  renameFile objectPath external
  createFileLink external objectPath

  -- verify must reject symlinked content object
  verifyResult <- runExecutable ["verify", "--repo", repository]
  assertLeftContaining
    "verify rejects a symlinked content object"
    ("object is not a regular file: " <> objectName)
    verifyResult

  -- restore must refuse to read or copy through a symlinked content object
  restoreResult <- runExecutable ["restore", "first", restored, "--repo", repository]
  assertLeftContaining
    "restore refuses a symlinked content object"
    ("object is not a regular file: " <> objectName)
    restoreResult
  contents <- listDirectory restored
  assertEqual "nothing was written through the symlinked object" (0 :: Int) (length contents)

  -- backup must not accept or preserve an existing symlink in objects/
  let secondSource = sandbox </> "second-source"
  createDirectory secondSource
  writeFile (secondSource </> "payload.txt") "object symlink payload"
  backupResult <- runExecutable ["backup", secondSource, "--repo", repository, "--name", "second"]
  assertLeftContaining
    "backup rejects an existing symlink in objects"
    ("object is not a regular file: " <> objectName)
    backupResult
  secondSnapshotExists <- doesPathExist (repository </> "snapshots" </> "second")
  assertEqual "second snapshot was not committed" False secondSnapshotExists

  -- dangling symlink in objects/ must also be rejected
  removeFile external
  danglingVerifyResult <- runExecutable ["verify", "--repo", repository]
  assertLeftContaining
    "verify rejects a dangling symlink content object"
    ("object is not a regular file: " <> objectName)
    danglingVerifyResult

  danglingRestoreResult <- runExecutable ["restore", "first", restored, "--repo", repository]
  assertLeftContaining
    "restore refuses a dangling symlink content object"
    ("object is not a regular file: " <> objectName)
    danglingRestoreResult

  danglingBackupResult <- runExecutable ["backup", secondSource, "--repo", repository, "--name", "second"]
  assertLeftContaining
    "backup rejects a dangling symlink in objects"
    ("object is not a regular file: " <> objectName)
    danglingBackupResult

testRejectsSymlinkedSnapshotLock :: IO ()
testRejectsSymlinkedSnapshotLock = withTemporaryDirectory "foldback-symlink-lock-test" $ \sandbox -> do
  let source = sandbox </> "source"
      repository = sandbox </> "repository"
      external = sandbox </> "precious"
  createDirectory source
  writeFile (source </> "payload.txt") "lock symlink payload"
  _ <- runExecutable ["backup", source, "--repo", repository, "--name", "first"]

  -- a symlinked snapshot lock must not truncate the external target
  writeFile external "PRECIOUS-DATA"
  createFileLink external (repository </> "snapshots" </> ".evil.lock")
  backupResult <- runExecutable ["backup", source, "--repo", repository, "--name", "evil"]
  assertLeftContaining
    "backup rejects a symlinked snapshot lock"
    "snapshot lock is not a regular file: evil"
    backupResult
  precious <- readFile external
  assertEqual "external file survives a symlinked snapshot lock" "PRECIOUS-DATA" precious
  evilSnapshotExists <- doesPathExist (repository </> "snapshots" </> "evil")
  assertEqual "no snapshot was committed through a symlinked lock" False evilSnapshotExists

  -- a dangling symlink lock must not create the external target
  let danglingTarget = sandbox </> "dangling-target"
  createFileLink danglingTarget (repository </> "snapshots" </> ".dangling.lock")
  danglingResult <- runExecutable ["backup", source, "--repo", repository, "--name", "dangling"]
  assertLeftContaining
    "backup rejects a dangling snapshot lock"
    "snapshot lock is not a regular file: dangling"
    danglingResult
  danglingTargetExists <- doesPathExist danglingTarget
  assertEqual "dangling lock target was not created" False danglingTargetExists

  -- a directory at the lock path is likewise not a regular file
  createDirectory (repository </> "snapshots" </> ".dir.lock")
  dirResult <- runExecutable ["backup", source, "--repo", repository, "--name", "dir"]
  assertLeftContaining
    "backup rejects a directory at the snapshot lock path"
    "snapshot lock is not a regular file: dir"
    dirResult

  -- a missing lock path still allows the named backup to succeed
  plainResult <- runExecutable ["backup", source, "--repo", repository, "--name", "plain"]
  assertRightContaining "backup succeeds with a missing lock path" "snapshot plain" plainResult

  -- a pre-existing regular lock file remains usable as before
  writeFile (repository </> "snapshots" </> ".regular.lock") "old lock bytes"
  regularResult <- runExecutable ["backup", source, "--repo", repository, "--name", "regular"]
  assertRightContaining "backup succeeds with a regular lock file" "snapshot regular" regularResult
  regularSnapshotExists <- doesPathExist (repository </> "snapshots" </> "regular")
  assertEqual "snapshot with a regular lock file was committed" True regularSnapshotExists

testRejectsSymlinkSourceRoot :: IO ()
testRejectsSymlinkSourceRoot = withTemporaryDirectory "foldback-symlink-root-test" $ \sandbox -> do
  let source = sandbox </> "source"
      sourceLink = sandbox </> "source-link"
      repository = sandbox </> "repository"
  createDirectory source
  createDirectoryLink source sourceLink
  backupResult <- runExecutable ["backup", sourceLink, "--repo", repository, "--name", "invalid"]
  assertLeftContaining "backup requires a real directory root" "source is not a directory:" backupResult

  backupSlashedResult <- runExecutable ["backup", sourceLink <> "/", "--repo", repository, "--name", "invalid"]
  assertLeftContaining
    "backup requires a real directory root, slash-suffixed"
    "source is not a directory:"
    backupSlashedResult

  backupDottedResult <- runExecutable ["backup", sourceLink <> "/.", "--repo", repository, "--name", "invalid"]
  assertLeftContaining
    "backup requires a real directory root, dot-suffixed"
    "source is not a directory:"
    backupDottedResult

  backupDotSlashedResult <- runExecutable ["backup", sourceLink <> "/./", "--repo", repository, "--name", "invalid"]
  assertLeftContaining
    "backup requires a real directory root, dot-and-slash-suffixed"
    "source is not a directory:"
    backupDotSlashedResult

  dotBackupResult <- runExecutable ["backup", source <> "/.", "--repo", repository, "--name", "dotted"]
  assertRightContaining "backup accepts a real directory with a dot suffix" "snapshot dotted" dotBackupResult

testRejectsOptionlikeSnapshotName :: IO ()
testRejectsOptionlikeSnapshotName = withTemporaryDirectory "foldback-optionlike-name-test" $ \sandbox -> do
  let source = sandbox </> "source"
      repository = sandbox </> "repository"
  createDirectory source
  writeFile (source </> "a.txt") "data"

  dashNamed <- runExecutable ["backup", source, "--repo", repository, "--name", "-w"]
  assertLeftContaining "backup refuses a leading-dash snapshot name" "--name requires a value" dashNamed
  dotNamed <- runExecutable ["backup", source, "--repo", repository, "--name", ".hidden"]
  assertLeftContaining "backup refuses a leading-dot snapshot name" "snapshot name" dotNamed
  repositoryExists <- doesPathExist repository
  assertEqual "refused names do not initialize a repository" False repositoryExists

  dashInside <- runExecutable ["backup", source, "--repo", repository, "--name", "my-backup"]
  assertEqual "dash inside the name is still accepted" (Right "snapshot my-backup: 1 file, 4 bytes\n") dashInside
  restoreResult <- runExecutable ["restore", "my-backup", sandbox </> "restored", "--repo", repository]
  assertRightContaining "dash-inside names restore cleanly" "restored my-backup" restoreResult

  -- A legacy snapshot whose name begins with '-' can still be listed, but
  -- only the terminator form can address it.
  let legacySnapshot =
        Snapshot
          { snapshotFormat = 1
          , snapshotName = "-old"
          , snapshotCreatedAt = 1
          , snapshotEntries = [Directory ".", RegularFile "a.txt" (Digest (sha256Hex "data")) 4]
          , snapshotFileCount = 1
          , snapshotTotalBytes = 4
          }
      legacyManifestPath = repository </> "snapshots" </> "-old"
  writeSnapshot legacyManifestPath legacySnapshot
  writeManifestDigest legacyManifestPath (snapshotDigest legacySnapshot)
  legacyListed <- runExecutable ["list", "--repo", repository]
  assertRightContaining "legacy dash-leading snapshot is listed" "-old\t1 files" legacyListed
  dashRestore <- runExecutable ["restore", "-old", sandbox </> "legacy-restored", "--repo", repository]
  assertLeftContaining "dash-leading snapshot needs the terminator" "unknown option: -old" dashRestore
  legacyRestored <- runExecutable ["restore", "--repo", repository, "--", "-old", sandbox </> "legacy-restored"]
  assertRightContaining "terminator restores a dash-leading snapshot" "restored -old" legacyRestored

  createDirectory (sandbox </> "-src")
  writeFile (sandbox </> "-src" </> "b.txt") "dash"
  dashSource <- bracket getCurrentDirectory setCurrentDirectory $ \_ -> do
    setCurrentDirectory sandbox
    runExecutable ["backup", "--repo", repository, "--name", "from-dash", "--", "-src"]
  assertRightContaining "terminator accepts a dash-leading source path" "snapshot from-dash" dashSource
  missingRepoAfterTerminator <- runExecutable ["restore", "--", "--repo", repository]
  assertLeftContaining "tokens after the terminator are positional" "--repo is required" missingRepoAfterTerminator

testRejectsInvalidSnapshotNameBeforeRepositoryInitialization :: IO ()
testRejectsInvalidSnapshotNameBeforeRepositoryInitialization =
  withTemporaryDirectory "foldback-invalid-name-initialization-test" $ \sandbox -> do
    let source = sandbox </> "source"
        repository = sandbox </> "repository"
        generatedRepository = sandbox </> "generated-repository"
    createDirectory source

    result <- runExecutable ["backup", source, "--repo", repository, "--name", " "]
    assertLeftContaining
      "backup rejects an invalid snapshot name"
      "snapshot names may contain only letters, digits, '.', '_' and '-'"
      result
    repositoryExists <- doesPathExist repository
    assertEqual
      "an invalid snapshot name does not initialize a new repository"
      False
      repositoryExists

    generatedResult <- runExecutable ["backup", source, "--repo", generatedRepository]
    assertRightContaining
      "backup accepts an automatically generated snapshot name"
      "snapshot "
      generatedResult
    generatedRepositoryExists <- doesPathExist generatedRepository
    assertEqual
      "an automatically named backup initializes its repository"
      True
      generatedRepositoryExists

testRejectsOverlongSnapshotName :: IO ()
testRejectsOverlongSnapshotName = withTemporaryDirectory "foldback-long-name" $ \sandbox -> do
  let source = sandbox </> "source"
      repository = sandbox </> "repository"
  createDirectory source
  result <- runExecutable ["backup", source, "--repo", repository, "--name", replicate 248 'a']
  assertLeftContaining "overlong name is a validation error" "snapshot name is too long" result
  exists <- doesPathExist repository
  assertEqual "overlong name does not initialize repository" False exists
  let fitting = replicate 247 'a'
  accepted <- runExecutable ["backup", source, "--repo", repository, "--name", fitting]
  assertRightContaining "boundary name commits" ("snapshot " <> fitting) accepted
  tooLongRead <- runExecutable ["restore", replicate 300 'a', sandbox </> "too-long-out", "--repo", repository]
  assertLeftContaining "overlong read-side name is a typed error" "snapshot name is too long" tooLongRead
  missingAtLimit <- runExecutable ["restore", replicate 255 'a', sandbox </> "missing-out", "--repo", repository]
  assertLeftContaining "255-byte missing name still reports absence" "snapshot does not exist:" missingAtLimit
  beforeSnapshots <- listDirectory (repository </> "snapshots")
  beforeObjects <- listDirectory (repository </> "objects")
  writeFile (source </> "new-file") "new content"
  rejected <- runExecutable ["backup", source, "--repo", repository, "--name", replicate 248 'a']
  assertLeftContaining "existing repository rejects overlong name" "snapshot name is too long" rejected
  afterSnapshots <- listDirectory (repository </> "snapshots")
  afterObjects <- listDirectory (repository </> "objects")
  assertEqual "no snapshot or lock added" (sort beforeSnapshots) (sort afterSnapshots)
  assertEqual "no object added" (sort beforeObjects) (sort afterObjects)

testRejectsOptionlikeRepositoryValue :: IO ()
testRejectsOptionlikeRepositoryValue = withTemporaryDirectory "foldback-optionlike-repo-test" $ \sandbox -> do
  let source = sandbox </> "source"
      workingDirectory = sandbox </> "work"
      repository = sandbox </> "repository"
      invalidArguments =
        [ ["backup", source, "--repo", "--name"]
        , ["backup", source, "--repo", "--name", "my-snap"]
        , ["backup", source, "--repo", "--repo", repository]
        ]
  createDirectory source
  createDirectory workingDirectory
  writeFile (source </> "a.txt") "data"

  results <- bracket getCurrentDirectory setCurrentDirectory $ \_ -> do
    setCurrentDirectory workingDirectory
    traverse runExecutable invalidArguments
  forM_ results (assertLeftContaining "--repo rejects an option-like value" "--repo requires a value")
  contents <- listDirectory workingDirectory
  assertEqual "an option-like repository value does not create a flag-named directory" (0 :: Int) (length contents)

testRejectsOptionlikeNameValue :: IO ()
testRejectsOptionlikeNameValue = withTemporaryDirectory "foldback-optionlike-name-value-test" $ \sandbox -> do
  let source = sandbox </> "source"
      repository = sandbox </> "repository"
      invalidArguments =
        [ ["backup", source, "--name", "--repo", repository]
        , ["backup", source, "--repo", repository, "--name", "--verbose"]
        , ["backup", source, "--repo", repository, "--name", "-h"]
        ]
  createDirectory source
  writeFile (source </> "a.txt") "data"

  results <- traverse runExecutable invalidArguments
  forM_ results (assertLeftContaining "--name rejects an option-like value" "--name requires a value")
  repositoryExists <- doesDirectoryExist repository
  assertEqual "an option-like name value does not create a repository" False repositoryExists

testRejectsSymlinkRestoreTarget :: IO ()
testRejectsSymlinkRestoreTarget = withTemporaryDirectory "foldback-symlink-target-test" $ \sandbox -> do
  let source = sandbox </> "source"
      repository = sandbox </> "repository"
      brokenTarget = sandbox </> "broken-target"
  createDirectory source
  createDirectory (sandbox </> "empty-target-directory")
  writeFile (source </> "a.txt") "data"
  _ <- runExecutable ["backup", source, "--repo", repository, "--name", "s1"]
  createFileLink (sandbox </> "missing-target") brokenTarget

  brokenResult <- runExecutable ["restore", "s1", brokenTarget, "--repo", repository]
  assertLeftContaining
    "restore refuses a dangling symlink target"
    "restore target is not a directory:"
    brokenResult

  brokenSlashedResult <- runExecutable ["restore", "s1", brokenTarget <> "/", "--repo", repository]
  assertLeftContaining
    "restore refuses a dangling symlink target, slash-suffixed"
    "restore target is not a directory:"
    brokenSlashedResult

  createFileLink (sandbox </> "empty-target-directory") (sandbox </> "valid-target")
  linkedResult <- runExecutable ["restore", "s1", sandbox </> "valid-target", "--repo", repository]
  assertLeftContaining
    "restore refuses a symlink target pointing at a real directory"
    "restore target is not a directory:"
    linkedResult
  contents <- listDirectory (sandbox </> "empty-target-directory")
  assertEqual "nothing was written through the refused symlink target" (0 :: Int) (length contents)

  linkedSlashedResult <- runExecutable ["restore", "s1", (sandbox </> "valid-target") <> "/", "--repo", repository]
  assertLeftContaining
    "restore refuses a symlink target pointing at a real directory, slash-suffixed"
    "restore target is not a directory:"
    linkedSlashedResult
  contentsAfterSlashed <- listDirectory (sandbox </> "empty-target-directory")
  assertEqual "nothing was written through the refused slashed symlink target" (0 :: Int) (length contentsAfterSlashed)

testRejectsSymlinkAncestorRestoreTarget :: IO ()
testRejectsSymlinkAncestorRestoreTarget = withTemporaryDirectory "foldback-symlink-ancestor-test" $ \sandbox -> do
  let source = sandbox </> "source"
      repository = sandbox </> "repository"
      outside = sandbox </> "outside"
  createDirectory source
  createDirectory outside
  writeFile (source </> "a.txt") "data"
  _ <- runExecutable ["backup", source, "--repo", repository, "--name", "s1"]
  createDirectoryLink outside (sandbox </> "linked-parent")

  newTargetResult <- runExecutable ["restore", "s1", sandbox </> "linked-parent" </> "new-target", "--repo", repository]
  assertLeftContaining
    "restore refuses a new target beneath a symlink ancestor"
    "restore target is not a directory:"
    newTargetResult
  contents <- listDirectory outside
  assertEqual "nothing was written through the symlink ancestor" (0 :: Int) (length contents)

  createDirectory (sandbox </> "linked-parent" </> "existing-empty")
  existingResult <- runExecutable ["restore", "s1", sandbox </> "linked-parent" </> "existing-empty", "--repo", repository]
  assertLeftContaining
    "restore refuses an existing target beneath a symlink ancestor"
    "restore target is not a directory:"
    existingResult
  contentsAfterExisting <- listDirectory outside
  assertEqual
    "only the fixture directory exists behind the refused existing target"
    (["existing-empty"] :: [String])
    contentsAfterExisting

  realResult <- runExecutable ["restore", "s1", sandbox </> "real-parent" </> "new-target", "--repo", repository]
  assertRightContaining "restore beneath a real ancestor still works" "restored s1" realResult
  restoredContent <- readFile (sandbox </> "real-parent" </> "new-target" </> "a.txt")
  assertEqual "restored content beneath a real ancestor" "data" restoredContent

testRejectsRestoreTargetBeneathRegularFile :: IO ()
testRejectsRestoreTargetBeneathRegularFile = withTemporaryDirectory "foldback-target-beneath-file-test" $ \sandbox -> do
  let source = sandbox </> "source"
      repository = sandbox </> "repository"
      blocker = sandbox </> "blocker"
  createDirectory source
  writeFile (source </> "a.txt") "data"
  _ <- runExecutable ["backup", source, "--repo", repository, "--name", "s1"]
  writeFile blocker "not a directory"

  beneathResult <- runExecutable ["restore", "s1", blocker </> "sub", "--repo", repository]
  assertLeftContaining
    "restore beneath a regular file is a typed refusal"
    ("restore target is not a directory: " <> blocker </> "sub")
    beneathResult
  blockerContent <- readFile blocker
  assertEqual "the regular file ancestor is untouched" "not a directory" blockerContent
  beneathExists <- doesPathExist (blocker </> "sub")
  assertEqual "nothing was created beneath the regular file" False beneathExists

  itselfResult <- runExecutable ["restore", "s1", blocker, "--repo", repository]
  assertLeftContaining
    "restore onto a regular file stays a typed refusal"
    ("restore target is not a directory: " <> blocker)
    itselfResult

  nestedResult <- runExecutable ["restore", "s1", sandbox </> "p" </> "q" </> "out", "--repo", repository]
  assertRightContaining "missing target under missing parents is still created" "restored s1" nestedResult

testRejectsEmptyRestoreTarget :: IO ()
testRejectsEmptyRestoreTarget = withTemporaryDirectory "foldback-empty-target-test" $ \sandbox -> do
  let source = sandbox </> "source"
      repository = sandbox </> "repository"
      workingDirectory = sandbox </> "work"
  createDirectory source
  createDirectory workingDirectory
  writeFile (source </> "data.txt") "from-backup"
  writeFile (workingDirectory </> "data.txt") "precious-local"
  writeFile (workingDirectory </> "other.txt") "unrelated-local"
  _ <- runExecutable ["backup", source, "--repo", repository, "--name", "s1"]

  previousDirectory <- getCurrentDirectory
  setCurrentDirectory workingDirectory
  emptyResult <- try (runExecutable ["restore", "s1", "", "--repo", repository])
  setCurrentDirectory previousDirectory
  case emptyResult of
    Right (Right output) -> error ("restore accepted an empty target: " <> show output)
    Right (Left message)
      | "restore target" `isInfixOf` message -> pure ()
      | otherwise -> error ("restore failed with an unexpected message: " <> message)
    Left exception -> error ("restore failed unexpectedly: " <> show (exception :: SomeException))

  surviving <- readFile (workingDirectory </> "data.txt")
  assertEqual "a matching local file survives an refused empty target" "precious-local" surviving
  untouched <- readFile (workingDirectory </> "other.txt")
  assertEqual "unrelated local files survive" "unrelated-local" untouched

testValidatesEmptyRestoreTargetFirst :: IO ()
testValidatesEmptyRestoreTargetFirst = withTemporaryDirectory "foldback-empty-target-order-test" $ \sandbox -> do
  let workingDirectory = sandbox </> "work"
      insideRepository = workingDirectory </> "repository"
      outsideRepository = sandbox </> "outside-repository"
      expected = Left "restore target cannot be empty\n"
  createDirectory workingDirectory
  _ <- createOrOpenRepository insideRepository
  _ <- createOrOpenRepository outsideRepository

  results <- bracket getCurrentDirectory setCurrentDirectory $ \_ -> do
    setCurrentDirectory workingDirectory
    insideResult <- runExecutable ["restore", "missing", "", "--repo", "repository"]
    outsideResult <- runExecutable ["restore", "missing", "", "--repo", outsideRepository]
    pure (insideResult, outsideResult)

  let (insideResult, outsideResult) = results
  assertEqual
    "empty target beats repository disjointness and missing snapshot lookup"
    (expected, expected)
    (insideResult, outsideResult)

testRejectsEmptyRepositoryPath :: IO ()
testRejectsEmptyRepositoryPath = withTemporaryDirectory "foldback-empty-repository-test" $ \sandbox -> do
  let source = sandbox </> "source"
      workingDirectory = sandbox </> "work"
  createDirectory source
  createDirectory workingDirectory
  writeFile (source </> "data.txt") "from-backup"

  result <- bracket getCurrentDirectory setCurrentDirectory $ \_ -> do
    setCurrentDirectory workingDirectory
    runExecutable ["backup", source, "--repo", "", "--name", "s1"]
  assertLeftContaining "backup rejects an empty repository path" "--repo cannot be empty" result
  contents <- listDirectory workingDirectory
  assertEqual "an empty repository path does not modify the working directory" (0 :: Int) (length contents)

testRejectsEmptyBackupSource :: IO ()
testRejectsEmptyBackupSource = withTemporaryDirectory "foldback-empty-source-test" $ \sandbox -> do
  let repository = sandbox </> "repository"
      workingDirectory = sandbox </> "work"
  createDirectory workingDirectory
  writeFile (workingDirectory </> "secret.txt") "sensitive data"

  result <- bracket getCurrentDirectory setCurrentDirectory $ \_ -> do
    setCurrentDirectory workingDirectory
    runExecutable ["backup", "", "--repo", repository, "--name", "s1"]
  assertLeftContaining "backup rejects an empty source path" "source cannot be empty" result
  repositoryCreated <- doesPathExist repository
  assertEqual "an empty source path does not create the repository" False repositoryCreated

testRejectsNameOutsideBackup :: IO ()
testRejectsNameOutsideBackup = withTemporaryDirectory "foldback-name-outside-backup-test" $ \sandbox -> do
  let source = sandbox </> "source"
      repository = sandbox </> "repository"
  createDirectory source
  writeFile (source </> "a.txt") "data"

  let rejectedArguments =
        [ ["restore", "snapshot", sandbox </> "restored", "--repo", repository, "--name", "first"]
        , ["restore", "snapshot", sandbox </> "restored", "--repo", repository, "--name"]
        , ["list", "--repo", repository, "--name", "first"]
        , ["list", "--repo", repository, "--name"]
        , ["verify", "--repo", repository, "--name", "first"]
        , ["verify", "--repo", repository, "--name"]
        ]
  results <- traverse runExecutable rejectedArguments
  forM_ results (assertLeftContaining "--name is refused outside backup" "--name is only valid for backup")

  namedResult <- runExecutable ["backup", source, "--repo", repository, "--name", "first"]
  assertEqual "backup still accepts a named snapshot" (Right "snapshot first: 1 file, 4 bytes\n") namedResult

  unnamedResult <- runExecutable ["backup", source, "--repo", repository, "--name"]
  assertLeftContaining "backup still reports a missing name value" "--name requires a value" unnamedResult

  duplicateResult <- runExecutable ["backup", source, "--repo", repository, "--name", "second", "--name", "third"]
  assertLeftContaining "backup still reports a repeated name flag" "--name may only be supplied once" duplicateResult

testToleratesForeignMetadataFiles :: IO ()
testToleratesForeignMetadataFiles = withTemporaryDirectory "foldback-foreign-metadata-test" $ \sandbox -> do
  let source = sandbox </> "source"
      repository = sandbox </> "repository"
  createDirectory source
  writeFile (source </> "a.txt") "important data"
  _ <- runExecutable ["backup", source, "--repo", repository, "--name", "s1"]

  writeFile (repository </> "snapshots" </> ".DS_Store") "\0\0\0\1Bud1\0\0\16\0"
  writeFile (repository </> "objects" </> ".DS_Store") "\0\0\0\1Bud1\0\0\16\0"
  writeFile (repository </> "snapshots" </> ".snapshot-leftover") "abandoned staging file"
  writeFile (repository </> "objects" </> ".incoming-abandoned") "abandoned staging file"

  listResult <- runExecutable ["list", "--repo", repository]
  assertEqual "list ignores foreign files in snapshots" (Right "s1\t1 files\t14 bytes\n") listResult

  verifyResult <- runExecutable ["verify", "--repo", repository]
  assertEqual "verify counts only real artifacts" (Right "verified 1 snapshots, 1 objects\n") verifyResult

  dotNamedBackup <- runExecutable ["backup", source, "--repo", repository, "--name", ".hidden"]
  assertLeftContaining "backup refuses a leading-dot snapshot name" "snapshot name" dotNamedBackup

  restoreResult <- runExecutable ["restore", "s1", sandbox </> "restored", "--repo", repository]
  assertRightContaining "restore of a real snapshot is unaffected" "restored s1" restoreResult

testDetectsManifestTampering :: IO ()
testDetectsManifestTampering = withTemporaryDirectory "foldback-manifest-tamper-test" $ \sandbox -> do
  let source = sandbox </> "source"
      repository = sandbox </> "repository"
  createDirectory source
  writeFile (source </> "a.txt") "precious data"
  _ <- runExecutable ["backup", source, "--repo", repository, "--name", "s"]

  rewriteManifestEntryName repository "s" "a.txt" "z.txt"

  verifyResult <- runExecutable ["verify", "--repo", repository]
  assertLeftContaining "verify identifies a damaged manifest" "corrupt snapshot" verifyResult

  restoreResult <- runExecutable ["restore", "s", sandbox </> "restored", "--repo", repository]
  assertLeftContaining "restore refuses a damaged manifest" "corrupt snapshot" restoreResult

-- Rewrites a manifest entry's path in place while keeping the record
-- well-formed, simulating on-disk damage the record layer alone cannot see.
rewriteManifestEntryName :: FilePath -> String -> String -> String -> IO ()
rewriteManifestEntryName repository name from to = do
  let manifestPath = repository </> "snapshots" </> name
  content <- readFile manifestPath
  damaged <- case breakOnFirst ('"' : from ++ "\"") content of
    Nothing -> error ("test fixture could not find " <> show from <> " in the manifest")
    Just (before, after) -> pure (before <> ('"' : to ++ "\"" <> after))
  length damaged `seq` writeFile manifestPath damaged

breakOnFirst :: String -> String -> Maybe (String, String)
breakOnFirst needle = go ""
 where
  go _ [] = Nothing
  go acc rest@(character : characters)
    | needle `isPrefixOf` rest = Just (reverse acc, drop (length needle) rest)
    | otherwise = go (character : acc) characters

testBoundsStreamingMemory :: IO ()
testBoundsStreamingMemory = withTemporaryDirectory "foldback-memory-bound-test" $ \sandbox -> do
  let source = sandbox </> "source"
      repository = sandbox </> "repository"
      restored = sandbox </> "restored"
      megabyte = 1024 * 1024
      size = 128 * megabyte
      bound = 30 * megabyte
  createDirectory source
  writeFilledFile (source </> "big.bin") size

  backupResidency <- measureResidency ["backup", source, "--repo", repository, "--name", "s1"]
  verifyResidency <- measureResidency ["verify", "--repo", repository]
  restoreResidency <- measureResidency ["restore", "s1", restored, "--repo", repository]

  forM_
    [ ("backup", backupResidency)
    , ("verify", verifyResidency)
    , ("restore", restoreResidency)
    ]
    (\(command, residency) ->
      assertBool
        (command <> " peak residency " <> show residency <> " exceeds the " <> show bound <> " bound")
        (residency <= bound))
 where
  writeFilledFile path size = withBinaryFile path WriteMode (fill chunk)
   where
    chunk = BS.replicate 1024 120
    fill block handle =
      forM_ [1 .. size `div` BS.length block] (\_ -> BS.hPut handle block)

testSidecarInstalledBeforeManifest :: IO ()
testSidecarInstalledBeforeManifest = withTemporaryDirectory "foldback-order-test" $ \sandbox -> do
  let source = sandbox </> "source"
      repository = sandbox </> "repository"
  createDirectory source
  forM_ [1 .. 50 :: Int] $ \i ->
    writeFile (source </> ("f" <> show i <> ".txt")) (replicate 2000 'a')
  let snapshotsDir = repository </> "snapshots"
  seenInversionRef <- newIORef False
  stopRef <- newIORef False
  let watcher = do
        stop <- readIORef stopRef
        unless stop $ do
          exists <- doesDirectoryExist snapshotsDir
          when exists $ do
            manifestExists <- doesFileExist (snapshotsDir </> "snap")
            sidecarExists <- doesFileExist (snapshotsDir </> ".snap.digest")
            when (manifestExists && not sidecarExists) $
              writeIORef seenInversionRef True
          watcher
  bracket (forkIO watcher) killThread $ \_ -> do
    backupResult <- runExecutable ["backup", source, "--repo", repository, "--name", "snap"]
    assertRightContaining "backup succeeds" "snapshot snap:" backupResult
    writeIORef stopRef True
  inversion <- readIORef seenInversionRef
  assertBool "digest sidecar must be installed before snapshot manifest is published" (not inversion)

testIncompleteSnapshotTolerated :: IO ()
testIncompleteSnapshotTolerated = withTemporaryDirectory "foldback-incomplete-test" $ \sandbox -> do
  let source = sandbox </> "source"
      repository = sandbox </> "repository"
  createDirectory source
  writeFile (source </> "a.txt") "first snapshot"
  backup1 <- runExecutable ["backup", source, "--repo", repository, "--name", "s1"]
  assertEqual "first backup succeeds" (Right "snapshot s1: 1 file, 14 bytes\n") backup1

  -- Simulate an interrupted backup of "s2" before the snapshot manifest is published.
  -- Only hidden/temporary files were created:
  -- 1. The digest sidecar staged and installed (.s2.digest)
  -- 2. Leftover staging temporary dotfiles (.snapshot-incomplete, .digest-incomplete)
  let snapshotsDir = repository </> "snapshots"
      incompleteSidecar = snapshotsDir </> ".s2.digest"
      incompleteSnapshotTemp = snapshotsDir </> ".snapshot-incomplete"
      incompleteDigestTemp = snapshotsDir </> ".digest-incomplete"
      incompleteObjectTemp = repository </> "objects" </> ".incoming-incomplete"
  writeFile incompleteSidecar "1234567890abcdef1234567890abcdef1234567890abcdef1234567890abcdef\n"
  writeFile incompleteSnapshotTemp "unfinalized snapshot manifest"
  writeFile incompleteDigestTemp "unfinalized digest content"
  writeFile incompleteObjectTemp "unfinalized object content"

  -- listSnapshots must ignore all foreign/dot files and list only s1 cleanly
  listResult <- runExecutable ["list", "--repo", repository]
  assertEqual "list ignores incomplete snapshot dotfiles" (Right "s1\t1 files\t14 bytes\n") listResult

  -- verifyRepository must ignore all foreign/dot files and verify s1 cleanly
  verifyResult <- runExecutable ["verify", "--repo", repository]
  assertEqual "verify ignores incomplete snapshot dotfiles" (Right "verified 1 snapshots, 1 objects\n") verifyResult

  -- Now complete a clean backup of s2
  writeFile (source </> "b.txt") "second snapshot"
  backup2 <- runExecutable ["backup", source, "--repo", repository, "--name", "s2"]
  assertEqual "subsequent backup of s2 succeeds" (Right "snapshot s2: 2 files, 29 bytes\n") backup2

  listAfter <- runExecutable ["list", "--repo", repository]
  assertEqual "list reports both snapshots" (Right "s1\t1 files\t14 bytes\ns2\t2 files\t29 bytes\n") listAfter

  verifyAfter <- runExecutable ["verify", "--repo", repository]
  assertEqual "verify reports both snapshots" (Right "verified 2 snapshots, 2 objects\n") verifyAfter

testPosixTempFileLeftovers :: IO ()
testPosixTempFileLeftovers = withTemporaryDirectory "foldback-posix-temp-test" $ \sandbox -> do
  let source = sandbox </> "source"
      repository = sandbox </> "repository"
  createDirectory source
  writeFile (source </> "a.txt") "important data"
  firstBackup <- runExecutable ["backup", source, "--repo", repository, "--name", "s1"]
  assertEqual "initial backup succeeds" (Right "snapshot s1: 1 file, 14 bytes\n") firstBackup

  objectTemp <- leaveStagingLeftover StagingObject (repository </> "objects")
  snapshotTemp <- leaveStagingLeftover StagingSnapshot (repository </> "snapshots")
  digestTemp <- leaveStagingLeftover StagingDigest (repository </> "snapshots")
  createDirectory (repository </> "snapshots" </> "123-0.snapshot-")
  createDirectory (repository </> "snapshots" </> ("123-0.snapshot-" <> replicate 240 'x'))
  assertBool "object temp file has the runtime POSIX shape" (not (isPrefixOf "." (takeFileName objectTemp)))
  assertBool "snapshot temp file has the runtime POSIX shape" (not (isPrefixOf "." (takeFileName snapshotTemp)))
  assertBool "digest temp file has the runtime POSIX shape" (not (isPrefixOf "." (takeFileName digestTemp)))

  listResult <- runExecutable ["list", "--repo", repository]
  assertEqual "list ignores POSIX temp-file leftovers" (Right "s1\t1 files\t14 bytes\n") listResult

  verifyResult <- runExecutable ["verify", "--repo", repository]
  assertEqual "verify ignores POSIX temp-file leftovers" (Right "verified 1 snapshots, 1 objects\n") verifyResult

  writeFile (source </> "b.txt") "second snapshot"
  secondBackup <- runExecutable ["backup", source, "--repo", repository, "--name", "s2"]
  assertEqual "subsequent backup succeeds with POSIX temp-file leftovers" (Right "snapshot s2: 2 files, 29 bytes\n") secondBackup

  listAfter <- runExecutable ["list", "--repo", repository]
  assertEqual "list reports committed snapshots after POSIX leftovers" (Right "s1\t1 files\t14 bytes\ns2\t2 files\t29 bytes\n") listAfter

  verifyAfter <- runExecutable ["verify", "--repo", repository]
  assertEqual "verify reports committed snapshots after POSIX leftovers" (Right "verified 2 snapshots, 2 objects\n") verifyAfter

-- For every staging kind, a run interrupted before its publish step must
-- leave behind a name that discovery recognizes, and nothing else; the name
-- comes from the production seam, never from a template copied into the test.
testInterruptedStagingLeavesRecognizedLeftovers :: IO ()
testInterruptedStagingLeavesRecognizedLeftovers = withTemporaryDirectory "foldback-staging-leftover-test" $ \sandbox -> do
  forM_ [minBound .. maxBound :: Staging] $ \staging -> do
    let directory = sandbox </> show staging
    createDirectory directory
    leftover <- leaveStagingLeftover staging directory
    assertEqual ("the leftover lives in the staging directory for " <> show staging) directory (takeDirectory leftover)
    assertBool ("discovery recognizes the " <> show staging <> " leftover " <> show leftover) (isStagingLeftover (takeFileName leftover))
  forM_ committedNames $ \name ->
    assertBool ("committed artifact is not a staging leftover: " <> name) (not (isStagingLeftover name))
 where
  committedNames =
    [ "s1"
    , "FORMAT"
    , "not-a-staging-name"
    , ".s1.digest"
    , "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
    ]

testRetainCommittedPosixShapedSnapshotNames :: IO ()
testRetainCommittedPosixShapedSnapshotNames = withTemporaryDirectory "foldback-posix-name-test" $ \sandbox -> do
  let source = sandbox </> "source"
      repository = sandbox </> "repository"
      snapshotName = "123-0.snapshot-"
  createDirectory source
  writeFile (source </> "a.txt") "important data"
  backupResult <- runExecutable ["backup", source, "--repo", repository, "--name", snapshotName]
  assertEqual "POSIX-shaped snapshot name can be committed" (Right "snapshot 123-0.snapshot-: 1 file, 14 bytes\n") backupResult

  listResult <- runExecutable ["list", "--repo", repository]
  assertEqual "committed POSIX-shaped snapshot remains listed" (Right "123-0.snapshot-\t1 files\t14 bytes\n") listResult

  verifyResult <- runExecutable ["verify", "--repo", repository]
  assertEqual "committed POSIX-shaped snapshot remains verifiable" (Right "verified 1 snapshots, 1 objects\n") verifyResult
  let sidecar = manifestDigestPath (repository </> "snapshots" </> snapshotName)
  removeFile sidecar
  createFileLink (sandbox </> "missing") sidecar
  forM_ [["list", "--repo", repository], ["verify", "--repo", repository]] $ \args -> do
    result <- runExecutable args
    assertLeftContaining "dangling digest still identifies committed POSIX-shaped snapshot" ("snapshot digest is not a regular file: " <> snapshotName) result
  let manifest = repository </> "snapshots" </> snapshotName
  renameFile manifest (sandbox </> "manifest")
  createFileLink (sandbox </> "manifest") manifest
  forM_ [["list", "--repo", repository], ["verify", "--repo", repository]] $ \args -> do
    result <- runExecutable args
    assertLeftContaining "dangling digest makes symlinked POSIX-shaped manifest discoverable" ("snapshot manifest is not a regular file: " <> snapshotName) result
  removeFile sidecar
  forM_ [["list", "--repo", repository], ["verify", "--repo", repository]] $ \args -> do
    result <- runExecutable args
    assertLeftContaining "symlinked POSIX-shaped manifest without sidecar is rejected" ("snapshot manifest is not a regular file: " <> snapshotName) result

testRejectsUnrelatedInvalidArtifacts :: IO ()
testRejectsUnrelatedInvalidArtifacts = do
  withTemporaryDirectory "foldback-invalid-object-test" $ \sandbox -> do
    let source = sandbox </> "source"
        repository = sandbox </> "repository"
    createDirectory source
    writeFile (source </> "a.txt") "important data"
    _ <- runExecutable ["backup", source, "--repo", repository, "--name", "s1"]
    writeFile (repository </> "objects" </> "not-a-staging-name") "invalid object"
    verifyResult <- runExecutable ["verify", "--repo", repository]
    assertLeftContaining "verify rejects unrelated invalid object entries" "invalid object name: not-a-staging-name" verifyResult

  withTemporaryDirectory "foldback-invalid-snapshot-test" $ \sandbox -> do
    let source = sandbox </> "source"
        repository = sandbox </> "repository"
    createDirectory source
    writeFile (source </> "a.txt") "important data"
    _ <- runExecutable ["backup", source, "--repo", repository, "--name", "s1"]
    writeFile (repository </> "snapshots" </> "not-a-staging-name") "invalid snapshot"
    listResult <- runExecutable ["list", "--repo", repository]
    assertLeftContaining "list rejects unrelated invalid snapshot entries" "invalid snapshot" listResult

testDigestSidecarAtomicStaging :: IO ()
testDigestSidecarAtomicStaging = withTemporaryDirectory "foldback-staging-test" $ \sandbox -> do
  let snapshotsDir = sandbox </> "snapshots"
      manifestPath = snapshotsDir </> "snap1"
      sidecarPath = manifestDigestPath manifestPath
      initialDigest = Digest "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
      updatedDigest = Digest "fedcba9876543210fedcba9876543210fedcba9876543210fedcba9876543210"
  createDirectory snapshotsDir

  -- 1. writeManifestDigest creates and installs the sidecar
  writeManifestDigest manifestPath initialDigest
  initialContent <- readFile sidecarPath
  assertEqual "sidecar contains formatted initial digest" (unDigest initialDigest <> "\n") initialContent
  fileStatus1 <- Posix.getFileStatus sidecarPath
  let initialInode = Posix.fileID fileStatus1

  -- Verify no leftover staging temporary files
  entriesAfterInitial <- listDirectory snapshotsDir
  let stagingFiles = filter isStagingLeftover entriesAfterInitial
  assertEqual "no staging temp files remain after successful write" ([] :: [String]) stagingFiles

  -- 2. writeManifestDigest atomically updates an existing sidecar with a new inode
  writeManifestDigest manifestPath updatedDigest
  updatedContent <- readFile sidecarPath
  assertEqual "sidecar contains atomically updated digest" (unDigest updatedDigest <> "\n") updatedContent
  fileStatus2 <- Posix.getFileStatus sidecarPath
  let updatedInode = Posix.fileID fileStatus2
  assertBool "atomic staging via rename allocates a new inode" (initialInode /= updatedInode)

  entriesAfterUpdate <- listDirectory snapshotsDir
  assertEqual "no staging temp files remain after atomic update" ([] :: [String]) (filter isStagingLeftover entriesAfterUpdate)

testLockName :: IO ()
testLockName = withTemporaryDirectory "foldback-lock-name" $ \sandbox -> do
  let source = sandbox </> "source"
      target = sandbox </> "target"
      name = ".foldback-restore.lock"
      repo = ["--repo", sandbox </> "repo"]
  createDirectory source
  writeFile (source </> name) "snapshot"
  runExecutable (["backup", source, "--name", "one"] <> repo) >>= assertRightContaining "backup" "snapshot one:"
  createDirectory target
  writeFile (target </> name) "existing"
  runExecutable (["restore", "one", target] <> repo) >>= assertLeftContaining "protect existing file" "restore target is not empty:"
  readFile (target </> name) >>= assertEqual "existing bytes" "existing"
  let fresh = sandbox </> "fresh"
  runExecutable (["restore", "one", fresh] <> repo) >>= assertRightContaining "restore" "restored one"
  readFile (fresh </> name) >>= assertEqual "snapshot bytes" "snapshot"

testConcurrentRestores :: IO ()
testConcurrentRestores = withTemporaryDirectory "foldback-concurrent-restore-test" $ \sandbox ->
  forM_ [1 .. 5 :: Int] $ \attempt -> do
    let caseDir = sandbox </> ("case-" <> show attempt)
        sourceA = caseDir </> "source-a"
        sourceB = caseDir </> "source-b"
        repository = caseDir </> "repository"
        target = caseDir </> "restored"
        fileNames = ["file-" <> show index | index <- [1 .. 40 :: Int]]
    createDirectoryIfMissing True sourceA
    createDirectoryIfMissing True sourceB
    forM_ fileNames $ \fileName -> do
      writeFile (sourceA </> fileName) ("alpha-" <> fileName)
      writeFile (sourceB </> fileName) ("bravo-" <> fileName)
    backupA <- runExecutable ["backup", sourceA, "--repo", repository, "--name", "snap-a"]
    assertRightContaining "fixture backup A" "snapshot snap-a:" backupA
    backupB <- runExecutable ["backup", sourceB, "--repo", repository, "--name", "snap-b"]
    assertRightContaining "fixture backup B" "snapshot snap-b:" backupB

    resultAVar <- newEmptyMVar
    resultBVar <- newEmptyMVar
    _ <- forkIO (runExecutable ["restore", "snap-a", target, "--repo", repository] >>= putMVar resultAVar)
    _ <- forkIO (runExecutable ["restore", "snap-b", target, "--repo", repository] >>= putMVar resultBVar)
    resultA <- takeMVar resultAVar
    resultB <- takeMVar resultBVar

    let successes = [output | Right output <- [resultA, resultB]]
        failures = [message | Left message <- [resultA, resultB]]
    assertEqual "exactly one concurrent restore succeeds" (1 :: Int) (length successes)
    assertEqual "exactly one concurrent restore fails" (1 :: Int) (length failures)
    case failures of
      [message] ->
        assertBool
          ("loser must report a non-empty target or a restore in progress, got: " <> message)
          (("restore target is not empty:" `isInfixOf` message)
            || ("restore already in progress:" `isInfixOf` message))
      _ -> error "expected one losing restore failure"
    let winnerPrefix = case (resultA, resultB) of
          (Right _, Left _) -> "alpha-"
          (Left _, Right _) -> "bravo-"
          _ -> error "expected one winning restore"
    restoredNames <- listDirectory target
    assertEqual "restored tree holds exactly the snapshot files" (sort fileNames) (sort restoredNames)
    forM_ fileNames $ \fileName -> do
      content <- readFile (target </> fileName)
      assertEqual ("restored content belongs to the winning snapshot: " <> fileName) (winnerPrefix <> fileName) content

testConcurrentSameSnapshotName :: IO ()
testConcurrentSameSnapshotName = withTemporaryDirectory "foldback-concurrent-name-test" $ \sandbox ->
  forM_ [1 .. 5 :: Int] $ \attempt -> do
    let caseDir = sandbox </> ("case-" <> show attempt)
        sourceA = caseDir </> "source-a"
        sourceB = caseDir </> "source-b"
        repository = caseDir </> "repository"
    createDirectoryIfMissing True sourceA
    createDirectoryIfMissing True sourceB
    writeFile (sourceA </> "a.bin") "from-a"
    writeFile (sourceB </> "b.bin") "from-b"

    resultAVar <- newEmptyMVar
    resultBVar <- newEmptyMVar
    _ <- forkIO (runExecutable ["backup", sourceA, "--repo", repository, "--name", "same"] >>= putMVar resultAVar)
    _ <- forkIO (runExecutable ["backup", sourceB, "--repo", repository, "--name", "same"] >>= putMVar resultBVar)
    resultA <- takeMVar resultAVar
    resultB <- takeMVar resultBVar

    let successes = [output | Right output <- [resultA, resultB]]
        failures = [message | Left message <- [resultA, resultB]]
    assertEqual "exactly one concurrent backup succeeds" (1 :: Int) (length successes)
    assertEqual "exactly one concurrent backup fails" (1 :: Int) (length failures)
    case failures of
      [message] ->
        assertBool
          ("loser must report snapshot already exists, got: " <> message)
          ("snapshot already exists: same" `isInfixOf` message)
      _ -> error "expected one colliding backup failure"
    case successes of
      [output] ->
        assertBool
          ("winner must report the snapshot, got: " <> output)
          ("snapshot same:" `isInfixOf` output)
      _ -> error "expected one colliding backup success"

    let expectedEntry = case (resultA, resultB) of
          (Right _, Left _) -> "RegularFile \"a.bin\""
          (Left _, Right _) -> "RegularFile \"b.bin\""
          _ -> error "expected mixed concurrent outcomes"
    manifest <- readFile (repository </> "snapshots" </> "same")
    assertBool "winning manifest matches the successful source tree" (expectedEntry `isInfixOf` manifest)

    snapshotNames <- filter (not . isPrefixOf ".") <$> listDirectory (repository </> "snapshots")
    assertEqual "only the winning snapshot name is published" ["same"] snapshotNames

    listResult <- runExecutable ["list", "--repo", repository]
    assertEqual "list shows a single snapshot" (Right "same\t1 files\t6 bytes\n") listResult

    verifyResult <- runExecutable ["verify", "--repo", repository]
    assertEqual "winning snapshot remains verifiable" (Right "verified 1 snapshots, 1 objects\n") verifyResult

    sequential <- runExecutable ["backup", sourceA, "--repo", repository, "--name", "same"]
    assertLeftContaining "sequential reuse of the name is still refused" "snapshot already exists: same" sequential

testRejectsSymlinkTraversalOrderIndependent :: IO ()
testRejectsSymlinkTraversalOrderIndependent = do
  let dummyDigest = Digest (replicate 64 'a')
      linkEntry = SymbolicLink "link" "target"
      childFile = RegularFile "link/child" dummyDigest 10
      childDir = Directory "link/sub"
      siblingFile = RegularFile "link_sibling" dummyDigest 10
      siblingDir = Directory "link_other"

  -- 1. Sibling paths with symlinks must pass validation regardless of order
  validatePaths [linkEntry, siblingFile, siblingDir]
  validatePaths [siblingFile, linkEntry, siblingDir]
  validatePaths [siblingFile, siblingDir, linkEntry]

  -- 2. Child after symlink must fail with "path descends through a symlink: <path>"
  resultAfterFile <- try (validatePaths [linkEntry, childFile])
  case resultAfterFile of
    Left (e :: FoldbackError) ->
      assertBool "child file after symlink error message" ("path descends through a symlink: link/child" `isInfixOf` displayException e)
    Right () ->
      error "expected validation failure when child file is after symlink, but it passed"

  -- 3. Child before symlink must fail with "path descends through a symlink: <path>"
  resultBeforeFile <- try (validatePaths [childFile, linkEntry])
  case resultBeforeFile of
    Left (e :: FoldbackError) ->
      assertBool "child file before symlink error message" ("path descends through a symlink: link/child" `isInfixOf` displayException e)
    Right () ->
      error "expected validation failure when child file is before symlink, but it passed"

  -- 4. Child directory before symlink must fail with "path descends through a symlink: <path>"
  resultBeforeDir <- try (validatePaths [childDir, linkEntry])
  case resultBeforeDir of
    Left (e :: FoldbackError) ->
      assertBool "child dir before symlink error message" ("path descends through a symlink: link/sub" `isInfixOf` displayException e)
    Right () ->
      error "expected validation failure when child dir is before symlink, but it passed"

  -- 5. Symlink descending through another symlink must fail regardless of order
  let nestedLink = SymbolicLink "link/nested" "target2"
  resultNestedAfter <- try (validatePaths [linkEntry, nestedLink])
  case resultNestedAfter of
    Left (e :: FoldbackError) ->
      assertBool "nested symlink after error message" ("path descends through a symlink: link/nested" `isInfixOf` displayException e)
    Right () ->
      error "expected validation failure when nested symlink is after symlink, but it passed"

  resultNestedBefore <- try (validatePaths [nestedLink, linkEntry])
  case resultNestedBefore of
    Left (e :: FoldbackError) ->
      assertBool "nested symlink before error message" ("path descends through a symlink: link/nested" `isInfixOf` displayException e)
    Right () ->
      error "expected validation failure when nested symlink is before symlink, but it passed"

  -- 6. End-to-end repository restore and verify reject out-of-order manifest entries upfront
  withTemporaryDirectory "foldback-order-independent-test" $ \sandbox -> do
    let source = sandbox </> "source"
        repository = sandbox </> "repository"
        restored = sandbox </> "restored"
    createDirectory source
    writeFile (source </> "dummy.txt") "content"
    _ <- runExecutable ["backup", source, "--repo", repository, "--name", "base"]

    let badSnapshot =
          Snapshot
            { snapshotFormat = 1
            , snapshotName = "bad"
            , snapshotCreatedAt = 1234567890
            , snapshotFileCount = 1
            , snapshotTotalBytes = 10
            , snapshotEntries =
                [ Directory "."
                , RegularFile "link/child" dummyDigest 10
                , SymbolicLink "link" "target"
                ]
            }
        manifestPath = repository </> "snapshots" </> "bad"
    writeSnapshot manifestPath badSnapshot
    writeManifestDigest manifestPath (snapshotDigest badSnapshot)

    restoreResult <- runExecutable ["restore", "bad", restored, "--repo", repository]
    assertLeftContaining "restore rejects manifest where child precedes symlink" "path descends through a symlink: link/child" restoreResult

    restoredExists <- doesPathExist restored
    assertBool "restore must fail upfront before creating the target directory" (not restoredExists)

    verifyResult <- runExecutable ["verify", "--repo", repository]
    assertLeftContaining "verify rejects manifest where child precedes symlink" "path descends through a symlink: link/child" verifyResult

testDeepPaths :: IO ()
testDeepPaths = do
  let dirs = take 80 (iterate (</> "a") "a")
      parents = map Directory dirs
      deep = foldl (</>) "a" (replicate 79 "a")
      ancestor = deep </> "block"
      child = ancestor </> "child"
      digest = Digest (replicate 64 'a')
      link = SymbolicLink ancestor "target"
      file = RegularFile ancestor digest 1
      descendant = Directory child
      check expected entries = do
        result <- try (validatePaths entries) :: IO (Either FoldbackError ())
        assertEqual "deep ancestor error" (Left expected) result
  validatePaths (parents <> [Directory (deep </> "valid")])
  forM_ [[link, descendant], [descendant, link]] $ \entries ->
    check (SnapshotPathThroughSymlink child) (parents <> entries)
  forM_ [[file, descendant], [descendant, file]] $ \entries ->
    check (SnapshotPathThroughRegularFile child) (parents <> entries)
  check (SnapshotPathThroughSymlink child) (parents <> [descendant, file, link])
  check (DuplicateSnapshotPath ancestor) (parents <> [file, link])

testRejectsIncoherentDirectoryTrees :: IO ()
testRejectsIncoherentDirectoryTrees = do
  let dummyDigest = Digest (replicate 64 'a')

  -- 1. Nested file path without parent Directory entry must fail validation
  resultMissingParentFile <- try (validatePaths [RegularFile "docs/guide.txt" dummyDigest 10])
  case resultMissingParentFile of
    Left (e :: FoldbackError) ->
      assertBool "missing parent for file error" ("missing parent directory" `isInfixOf` displayException e)
    Right () ->
      error "expected validation failure when file parent directory is missing, but it passed"

  -- 2. Nested directory path without parent Directory entry must fail validation
  resultMissingParentDir <- try (validatePaths [Directory "docs/sub"])
  case resultMissingParentDir of
    Left (e :: FoldbackError) ->
      assertBool "missing parent for dir error" ("missing parent directory" `isInfixOf` displayException e)
    Right () ->
      error "expected validation failure when dir parent directory is missing, but it passed"

  -- 3. Out-of-order Directory entry appearing after its child must fail validation
  resultOutOfOrder <- try (validatePaths [Directory "docs/sub", Directory "docs"])
  case resultOutOfOrder of
    Left (e :: FoldbackError) ->
      assertBool "out of order directory error" ("missing parent directory" `isInfixOf` displayException e)
    Right () ->
      error "expected validation failure when directory appears after child, but it passed"

  -- 4. RegularFile as an ancestor prefix of a Directory must fail validation (both orders)
  resultFilePrefixDir <- try (validatePaths [RegularFile "docs" dummyDigest 10, Directory "docs/sub"])
  case resultFilePrefixDir of
    Left (e :: FoldbackError) ->
      assertBool "regular file prefix of dir error" ("path descends through a regular file: docs/sub" `isInfixOf` displayException e)
    Right () ->
      error "expected validation failure when regular file is ancestor of dir, but it passed"

  resultFilePrefixDirRev <- try (validatePaths [Directory "docs/sub", RegularFile "docs" dummyDigest 10])
  case resultFilePrefixDirRev of
    Left (e :: FoldbackError) ->
      assertBool "out of order regular file prefix of dir error" ("path descends through a regular file: docs/sub" `isInfixOf` displayException e)
    Right () ->
      error "expected validation failure when dir precedes regular file ancestor, but it passed"

  -- 5. RegularFile as an ancestor prefix of another RegularFile must fail validation (both orders)
  resultFilePrefixFile <- try (validatePaths [RegularFile "docs" dummyDigest 10, RegularFile "docs/child.txt" dummyDigest 5])
  case resultFilePrefixFile of
    Left (e :: FoldbackError) ->
      assertBool "regular file prefix of file error" ("path descends through a regular file: docs/child.txt" `isInfixOf` displayException e)
    Right () ->
      error "expected validation failure when regular file is ancestor of file, but it passed"

  resultFilePrefixFileRev <- try (validatePaths [RegularFile "docs/child.txt" dummyDigest 5, RegularFile "docs" dummyDigest 10])
  case resultFilePrefixFileRev of
    Left (e :: FoldbackError) ->
      assertBool "out of order regular file prefix of file error" ("path descends through a regular file: docs/child.txt" `isInfixOf` displayException e)
    Right () ->
      error "expected validation failure when file precedes regular file ancestor, but it passed"

  -- 6. End-to-end repository verify and restore reject incoherent directory trees upfront
  withTemporaryDirectory "foldback-incoherent-tree-test" $ \sandbox -> do
    let source = sandbox </> "source"
        repository = sandbox </> "repository"
        restored = sandbox </> "restored"
    createDirectory source
    writeFile (source </> "dummy.txt") "content"
    _ <- runExecutable ["backup", source, "--repo", repository, "--name", "base"]

    -- (a) Missing parent directory snapshot
    let missingParentSnap =
          Snapshot
            { snapshotFormat = 1
            , snapshotName = "missing-parent"
            , snapshotCreatedAt = 1234567890
            , snapshotFileCount = 1
            , snapshotTotalBytes = 10
            , snapshotEntries =
                [ Directory "."
                , RegularFile "docs/child" dummyDigest 10
                ]
            }
        missingParentPath = repository </> "snapshots" </> "missing-parent"
    writeSnapshot missingParentPath missingParentSnap
    writeManifestDigest missingParentPath (snapshotDigest missingParentSnap)

    verifyMissingParent <- runExecutable ["verify", "--repo", repository]
    assertLeftContaining "verify rejects manifest with missing parent directory" "missing parent directory: docs" verifyMissingParent

    restoreMissingParent <- runExecutable ["restore", "missing-parent", restored, "--repo", repository]
    assertLeftContaining "restore rejects manifest with missing parent directory" "missing parent directory: docs" restoreMissingParent

    restoredExists1 <- doesPathExist restored
    assertBool "restore must fail upfront before creating the target directory" (not restoredExists1)

    -- (b) Out-of-order directory snapshot
    let outOfOrderSnap =
          Snapshot
            { snapshotFormat = 1
            , snapshotName = "out-of-order"
            , snapshotCreatedAt = 1234567891
            , snapshotFileCount = 0
            , snapshotTotalBytes = 0
            , snapshotEntries =
                [ Directory "."
                , Directory "docs/sub"
                , Directory "docs"
                ]
            }
        outOfOrderPath = repository </> "snapshots" </> "out-of-order"
    writeSnapshot outOfOrderPath outOfOrderSnap
    writeManifestDigest outOfOrderPath (snapshotDigest outOfOrderSnap)

    verifyOutOfOrder <- runExecutable ["verify", "--repo", repository]
    assertLeftContaining "verify rejects manifest with out-of-order directory" "missing parent directory: docs" verifyOutOfOrder

    restoreOutOfOrder <- runExecutable ["restore", "out-of-order", restored, "--repo", repository]
    assertLeftContaining "restore rejects manifest with out-of-order directory" "missing parent directory: docs" restoreOutOfOrder

    restoredExists2 <- doesPathExist restored
    assertBool "restore out-of-order must fail upfront before creating target" (not restoredExists2)

    -- (c) File prefix collision snapshot
    let fileCollisionSnap =
          Snapshot
            { snapshotFormat = 1
            , snapshotName = "file-collision"
            , snapshotCreatedAt = 1234567892
            , snapshotFileCount = 1
            , snapshotTotalBytes = 10
            , snapshotEntries =
                [ Directory "."
                , RegularFile "docs" dummyDigest 10
                , Directory "docs/sub"
                ]
            }
        fileCollisionPath = repository </> "snapshots" </> "file-collision"
    writeSnapshot fileCollisionPath fileCollisionSnap
    writeManifestDigest fileCollisionPath (snapshotDigest fileCollisionSnap)

    verifyFileCollision <- runExecutable ["verify", "--repo", repository]
    assertLeftContaining "verify rejects manifest with file-prefix collision" "path descends through a regular file: docs/sub" verifyFileCollision

    restoreFileCollision <- runExecutable ["restore", "file-collision", restored, "--repo", repository]
    assertLeftContaining "restore rejects manifest with file-prefix collision" "path descends through a regular file: docs/sub" restoreFileCollision

    restoredExists3 <- doesPathExist restored
    assertBool "restore file-collision must fail upfront before creating target" (not restoredExists3)

testRejectsInteriorNulSnapshotPaths :: IO ()
testRejectsInteriorNulSnapshotPaths = do
  let nulPath = "a" ++ [toEnum 0] ++ "b"
      dummyDigest = Digest (replicate 64 'a')
      assertRejected entry blamed = do
        result <- try (validatePaths [entry]) :: IO (Either FoldbackError ())
        assertEqual
          "NUL in an entry path or symlink target is unsafe"
          (Left (UnsafeSnapshotPath blamed))
          result
  assertRejected (Directory nulPath) nulPath
  assertRejected (RegularFile nulPath dummyDigest 2) nulPath
  assertRejected (SymbolicLink nulPath "ok") nulPath
  assertRejected (SymbolicLink "lnk" nulPath) nulPath
  -- Targets are not relative snapshot paths. Absolute targets and ".." stay
  -- accepted; only a NUL in the target is refused.
  validatePaths [SymbolicLink "lnk" "ok"]
  validatePaths [SymbolicLink "lnk" "/abs"]
  validatePaths [SymbolicLink "lnk" "../out"]

  withTemporaryDirectory "foldback-nul-symlink-ok" $ \sandbox -> do
    let source = sandbox </> "source"
        repository = sandbox </> "repository"
        restored = sandbox </> "restored"
    createDirectory source
    writeFile (source </> "f") "hi"
    createFileLink "f" (source </> "lnk")
    backupResult <- runExecutable ["backup", source, "--repo", repository, "--name", "base"]
    assertRightContaining "backup of an ordinary symlink commits" "snapshot base:" backupResult
    listResult <- runExecutable ["list", "--repo", repository]
    assertRightContaining "list accepts an ordinary symlink snapshot" "base" listResult
    verifyResult <- runExecutable ["verify", "--repo", repository]
    assertRightContaining "verify accepts an ordinary symlink snapshot" "verified 1 snapshots" verifyResult
    restoreResult <- runExecutable ["restore", "base", restored, "--repo", repository]
    assertRightContaining "restore applies an ordinary symlink snapshot" "restored base" restoreResult
    restoredTarget <- getSymbolicLinkTarget (restored </> "lnk")
    assertEqual "restored ordinary symlink target" "f" restoredTarget

  let content = "hi"
      plantedDigest = Digest (sha256Hex content)
      directorySnapshot =
        Snapshot
          { snapshotFormat = 1
          , snapshotName = "nul-dir"
          , snapshotCreatedAt = 1
          , snapshotEntries = [Directory ".", Directory nulPath]
          , snapshotFileCount = 0
          , snapshotTotalBytes = 0
          }
      fileSnapshot =
        Snapshot
          { snapshotFormat = 1
          , snapshotName = "nul-file"
          , snapshotCreatedAt = 1
          , snapshotEntries = [Directory ".", RegularFile nulPath plantedDigest 2]
          , snapshotFileCount = 1
          , snapshotTotalBytes = 2
          }
      linkSnapshot =
        Snapshot
          { snapshotFormat = 1
          , snapshotName = "nul-link"
          , snapshotCreatedAt = 1
          , snapshotEntries = [Directory ".", SymbolicLink "lnk" nulPath]
          , snapshotFileCount = 0
          , snapshotTotalBytes = 0
          }
      linkPathSnapshot =
        Snapshot
          { snapshotFormat = 1
          , snapshotName = "nul-link-path"
          , snapshotCreatedAt = 1
          , snapshotEntries = [Directory ".", SymbolicLink nulPath "ok"]
          , snapshotFileCount = 0
          , snapshotTotalBytes = 0
          }
  rejectCommittedNulSnapshot "directory entry path" directorySnapshot nulPath content
  rejectCommittedNulSnapshot "regular-file entry path" fileSnapshot nulPath content
  rejectCommittedNulSnapshot "symlink entry path" linkPathSnapshot nulPath content
  rejectCommittedNulSnapshot "symlink target" linkSnapshot nulPath content

rejectCommittedNulSnapshot :: String -> Snapshot -> String -> String -> IO ()
rejectCommittedNulSnapshot label snapshot blamed content =
  withTemporaryDirectory "foldback-nul-snapshot" $ \sandbox -> do
    let source = sandbox </> "source"
        repositoryPath = sandbox </> "repository"
        restored = sandbox </> "restored"
    createDirectory source
    writeFile (source </> "f") content
    planted <- runExecutable ["backup", source, "--repo", repositoryPath, "--name", "base"]
    assertRightContaining (label <> " fixture backup") "snapshot base:" planted
    let manifestPath = repositoryPath </> "snapshots" </> snapshotName snapshot
    writeSnapshot manifestPath snapshot
    writeManifestDigest manifestPath (snapshotDigest snapshot)

    listResult <- runExecutable ["list", "--repo", repositoryPath]
    expectUnsafeSnapshotPath (label <> " list") blamed listResult
    verifyResult <- runExecutable ["verify", "--repo", repositoryPath]
    expectUnsafeSnapshotPath (label <> " verify") blamed verifyResult
    restoreResult <- runExecutable ["restore", snapshotName snapshot, restored, "--repo", repositoryPath]
    expectUnsafeSnapshotPath (label <> " restore") blamed restoreResult
    restoredExists <- doesPathExist restored
    assertEqual (label <> " restore writes nothing") False restoredExists

expectUnsafeSnapshotPath :: String -> String -> Either String a -> IO ()
expectUnsafeSnapshotPath label blamed result = case result of
  Left actual
    | ("unsafe snapshot path: " <> blamed) `isInfixOf` actual
    && not ("checkForInteriorNuls" `isInfixOf` actual) ->
        pure ()
  _ -> error (label <> "\nexpected unsafe snapshot path naming the NUL text")

testRejectsUnappliableSnapshotPaths :: IO ()
testRejectsUnappliableSnapshotPaths = do
  let dummyDigest = Digest (replicate 64 'a')
      longComponent = replicate 300 'a'
      maxComponent = replicate 255 'b'
      assertUnsafe label entries blamed = do
        result <- try (validatePaths entries) :: IO (Either FoldbackError ())
        assertEqual label (Left (UnsafeSnapshotPath blamed)) result
  assertUnsafe "empty symlink target is unsafe" [SymbolicLink "lnk" ""] ""
  assertUnsafe "over-long directory component is unsafe" [Directory longComponent] longComponent
  assertUnsafe "over-long file component is unsafe" [RegularFile longComponent dummyDigest 1] longComponent
  validatePaths [Directory maxComponent, RegularFile (maxComponent </> "f") dummyDigest 1]

  let content = "hi"
      plantedDigest = Digest (sha256Hex content)
      emptyLinkSnapshot =
        Snapshot
          { snapshotFormat = 1
          , snapshotName = "empty-link"
          , snapshotCreatedAt = 1
          , snapshotEntries = [Directory ".", SymbolicLink "lnk" ""]
          , snapshotFileCount = 0
          , snapshotTotalBytes = 0
          }
      longComponentSnapshot =
        Snapshot
          { snapshotFormat = 1
          , snapshotName = "long-component"
          , snapshotCreatedAt = 1
          , snapshotEntries = [Directory ".", Directory longComponent, RegularFile (longComponent </> "f") plantedDigest 2]
          , snapshotFileCount = 1
          , snapshotTotalBytes = 2
          }
  rejectCommittedNulSnapshot "empty symlink target" emptyLinkSnapshot "" content
  rejectCommittedNulSnapshot "over-long path component" longComponentSnapshot longComponent content

  withTemporaryDirectory "foldback-max-component-ok" $ \sandbox -> do
    let source = sandbox </> "source"
        repositoryPath = sandbox </> "repository"
        restored = sandbox </> "restored"
    createDirectory source
    writeFile (source </> "f") content
    planted <- runExecutable ["backup", source, "--repo", repositoryPath, "--name", "base"]
    assertRightContaining "boundary-component fixture backup" "snapshot base:" planted
    let snapshot =
          Snapshot
            { snapshotFormat = 1
            , snapshotName = "max-component"
            , snapshotCreatedAt = 1
            , snapshotEntries = [Directory ".", Directory maxComponent, RegularFile (maxComponent </> "f") plantedDigest 2]
            , snapshotFileCount = 1
            , snapshotTotalBytes = 2
            }
        manifestPath = repositoryPath </> "snapshots" </> "max-component"
    writeSnapshot manifestPath snapshot
    writeManifestDigest manifestPath (snapshotDigest snapshot)
    verifyResult <- runExecutable ["verify", "--repo", repositoryPath]
    assertRightContaining "verify accepts a maximal path component" "verified 2 snapshots" verifyResult
    restoreResult <- runExecutable ["restore", "max-component", restored, "--repo", repositoryPath]
    assertRightContaining "restore applies a maximal path component" "restored max-component" restoreResult
    restoredContent <- readFile (restored </> maxComponent </> "f")
    assertEqual "restored maximal-component content" content restoredContent

testRejectsTrailingSlashSnapshotPaths :: IO ()
testRejectsTrailingSlashSnapshotPaths = do
  let trailingSlashEntries = [Directory "folder", Directory "folder/"]
  validationResult <- try (validatePaths trailingSlashEntries) :: IO (Either FoldbackError ())
  case validationResult of
    Left exception ->
      assertBool
        "direct path validation reports a trailing-slash path as unsafe"
        ("unsafe snapshot path: folder/" `isInfixOf` displayException exception)
    Right () -> error "expected direct validation to reject a trailing-slash path"

  withTemporaryDirectory "foldback-trailing-slash-test" $ \sandbox -> do
    let repositoryPath = sandbox </> "repository"
        restored = sandbox </> "restored"
    _ <- createOrOpenRepository repositoryPath
    let snapshot =
          Snapshot
            { snapshotFormat = 1
            , snapshotName = "trailing-dir"
            , snapshotCreatedAt = 1234567890
            , snapshotFileCount = 0
            , snapshotTotalBytes = 0
            , snapshotEntries = Directory "." : trailingSlashEntries
            }
        manifestPath = repositoryPath </> "snapshots" </> "trailing-dir"
    writeSnapshot manifestPath snapshot
    writeManifestDigest manifestPath (snapshotDigest snapshot)

    listResult <- runExecutable ["list", "--repo", repositoryPath]
    assertLeftContaining "list rejects a trailing-slash path" "unsafe snapshot path: folder/" listResult

    verifyResult <- runExecutable ["verify", "--repo", repositoryPath]
    assertLeftContaining "verify rejects a trailing-slash path" "unsafe snapshot path: folder/" verifyResult

    restoreResult <- runExecutable ["restore", "trailing-dir", restored, "--repo", repositoryPath]
    assertLeftContaining "restore rejects a trailing-slash path" "unsafe snapshot path: folder/" restoreResult
    restoredExists <- doesPathExist restored
    assertEqual "restore rejects the manifest before creating its target" False restoredExists

testHelp :: IO ()
testHelp = do
  helpResult <- runExecutable ["--help"]
  assertRightContaining "help explains backup usage" "foldback backup SOURCE" helpResult
  helpExtra <- runExecutable ["--help", "backup"]
  assertRightContaining "help with extra arguments still prints usage" "foldback backup SOURCE" helpExtra
  versionResult <- runExecutable ["--version"]
  assertRightContaining "version prints the program version" "foldback " versionResult
  versionExtra <- runExecutable ["--version", "extra"]
  assertRightContaining "version with extra arguments still prints the version" "foldback " versionExtra

testOutputEncoding :: IO ()
testOutputEncoding = withTemporaryDirectory "foldback-output-encoding-test" $ \sandbox -> do
  let source = sandbox </> "source"
      repository = sandbox </> "repository"
      -- U+DCFF/U+DCFE are the surrogate escapes GHC uses for the raw bytes
      -- 0xFF/0xFE, which no UTF-8 locale encoding can represent.
      invalidTarget = sandbox </> [toEnum 0xDCFF, toEnum 0xDCFE]
      cafe = "caf\233"
  createDirectory source
  writeFile (source </> "a.txt") "data"
  _ <- runExecutable ["backup", source, "--repo", repository, "--name", "s1"]

  -- The property under test: path bytes that output cannot represent must
  -- never corrupt a receipt or dump a runtime backtrace. Where the
  -- platform filename encoding round-trips such bytes (Linux), the restore
  -- succeeds with exact content. Where it refuses them outright (macOS GHC
  -- rejects surrogate escapes when creating paths), a clean typed refusal
  -- is the correct outcome instead.
  -- GHC truncates argv at surrogate escapes when spawning, so raw bytes
  -- must reach the child through the shell: printf emits them literally.
  let rawRestore = "exec foldback restore s1 \"" ++ sandbox ++ "/$(printf '\\377\\376')\" --repo \"" ++ repository ++ "\""
  restored <- runShellExecutable rawRestore
  assertRestoredOrCleanRefusal "invalid-byte target" restored (invalidTarget </> "a.txt")

  withLocale "C" $ do
    cResult <- runExecutable ["restore", "s1", sandbox </> cafe, "--repo", repository]
    assertRestoredOrCleanRefusal "LANG=C target" cResult (sandbox </> cafe </> "a.txt")

  withLocale "C.UTF-8" $ do
    utfResult <- runExecutable ["restore", "s1", sandbox </> (cafe ++ "-u"), "--repo", repository]
    assertRightContaining "restore under a UTF-8 locale exits successfully" "restored s1" utfResult
    uContent <- readFile (sandbox </> (cafe ++ "-u") </> "a.txt")
    assertEqual "UTF-8 locale target content is restored" "data" uContent

    writeFile (sandbox </> (cafe ++ "-file")) "not a directory"
    typedError <- runExecutable ["backup", sandbox </> (cafe ++ "-file"), "--repo", repository, "--name", "s2"]
    assertLeftContaining "typed error naming a non-ASCII path stays coherent" "source is not a directory:" typedError
    case typedError of
      Left message -> assertCleanLine "no runtime backtrace dump corrupts the error" message
      Right _ -> error "expected a typed error for a file source"
 where
  assertRestoredOrCleanRefusal :: String -> Either String String -> FilePath -> IO ()
  assertRestoredOrCleanRefusal label result contentPath = case result of
    Right actual | "restored s1" `isInfixOf` actual -> do
      content <- readFile contentPath
      assertEqual (label <> " content is restored") "data" content
    Left message | os == "darwin" && label == "invalid-byte target" ->
      assertEqual "exact typed refusal" ("restore target is unavailable: " <> (takeDirectory (takeDirectory contentPath) </> "??\n")) message
    other -> error (label <> " produced an unexpected result: " <> show other)
  assertCleanLine label message =
    assertBool label
      (not ("Uncaught exception" `isInfixOf` message)
        && not ("HasCallStack" `isInfixOf` message)
        && length (filter (== '\n') message) <= 1)
  withLocale value action = bracket saveLocale restoreLocale $ \_ -> do
    setEnv "LANG" value
    setEnv "LC_ALL" value
    action
  saveLocale = do
    lang <- lookupEnv "LANG"
    allVariables <- lookupEnv "LC_ALL"
    pure (lang, allVariables)
  restoreLocale (lang, allVariables) = do
    case lang of
      Nothing -> unsetEnv "LANG"
      Just value -> setEnv "LANG" value
    case allVariables of
      Nothing -> unsetEnv "LC_ALL"
      Just value -> setEnv "LC_ALL" value

runExecutable :: [String] -> IO (Either String String)
runExecutable arguments = do
  (exitCode, standardOutput, standardError) <- readProcessWithExitCode "foldback" arguments ""
  pure $ case exitCode of
    ExitSuccess -> Right standardOutput
    ExitFailure _ -> Left standardError

runShellExecutable :: String -> IO (Either String String)
runShellExecutable script = do
  (exitCode, standardOutput, standardError) <- readProcessWithExitCode "sh" ["-c", script] ""
  pure $ case exitCode of
    ExitSuccess -> Right standardOutput
    ExitFailure _ -> Left standardError

runExecutableWithDescriptorLimit :: Int -> [String] -> IO (Either String String)
runExecutableWithDescriptorLimit limit arguments = do
  let script = "ulimit -n " <> show limit <> " && exec foldback \"$@\""
  (exitCode, standardOutput, standardError) <-
    readProcessWithExitCode "sh" (["-c", script, "foldback"] <> arguments) ""
  pure $ case exitCode of
    ExitSuccess -> Right standardOutput
    ExitFailure _ -> Left standardError

sha256Hex :: String -> String
sha256Hex content = concatMap hexByte (BS.unpack (SHA256.hash (BS.pack (map (fromIntegral . fromEnum) content))))
 where
  hexByte byte = case showHex byte "" of
    [digit] -> ['0', digit]
    digits -> digits

withTemporaryDirectory :: String -> (FilePath -> IO a) -> IO a
withTemporaryDirectory template = bracket acquire cleanup
 where
  acquire = do
    temporaryRoot <- getTemporaryDirectory
    -- The system temporary directory may itself sit behind a symlink (e.g.
    -- /var -> /private/var on macOS), which restore now refuses to traverse.
    -- Work from the canonical root so tests exercise ordinary hierarchies.
    canonicalRoot <- canonicalizePath temporaryRoot
    (path, handle) <- openTempFile canonicalRoot template
    hClose handle
    removeFile path
    createDirectoryIfMissing True path
    pure path

  cleanup path = do
    exists <- doesPathExist path
    if exists then removePathForcibly path else pure ()

-- Validation runs on every list, restore, and verify, so its cost must grow
-- with the manifest rather than with the square of it. Quadrupling a flat
-- manifest costs ~16x under pairwise prefix scans and ~4-5x when each entry
-- probes an index; the 8x bound separates the two without timing noise.
testPathValidationScalesSubquadratically :: IO ()
testPathValidationScalesSubquadratically = do
  let dummyDigest = Digest (replicate 64 'a')
      flatManifest count =
        concat
          [ [ RegularFile ("file-" <> show index) dummyDigest 1
            , SymbolicLink ("link-" <> show index) "target"
            ]
          | index <- [1 .. count :: Int]
          ]
      timeValidation count = do
        let manifest = flatManifest count
        -- Force the manifest before timing so only validation is measured.
        _ <- pure $! sum (map (length . entryPathOf) manifest)
        samples <- traverse (const (timed (validatePaths manifest))) [1 .. 3 :: Int]
        pure (minimum samples)
      timed :: IO () -> IO Double
      timed action = do
        start <- getMonotonicTime
        action
        end <- getMonotonicTime
        pure (end - start)
      entryPathOf (Directory path) = path
      entryPathOf (RegularFile path _ _) = path
      entryPathOf (SymbolicLink path _) = path
  small <- timeValidation 1000
  large <- timeValidation 4000
  assertBool
    ("path validation grew " <> show (large / small) <> "x for 4x entries (" <> show small <> "s -> " <> show large <> "s)")
    (large / small < 8)

-- Run the production staging seam with a publish step that fails, as an
-- interrupted writer would, and recreate the temporary file it cleaned up so
-- the directory holds exactly the name a killed process would have left.
leaveStagingLeftover :: Staging -> FilePath -> IO FilePath
leaveStagingLeftover staging directory = do
  pathRef <- newIORef Nothing
  result <-
    try
      ( withStagedFile staging directory (\handle -> hPutStr handle "abandoned staging file") $ \temporaryPath () -> do
          writeIORef pathRef (Just temporaryPath)
          ioError (userError "interrupted before publish")
      )
  case result :: Either IOException () of
    Left _ -> pure ()
    Right () -> error "staging publish step unexpectedly succeeded"
  captured <- readIORef pathRef
  case captured of
    Nothing -> error ("staging never reached its publish step for " <> show staging)
    Just path -> do
      cleanedUp <- not <$> doesPathExist path
      assertBool ("staging cleans up its temporary file after a failed publish: " <> path) cleanedUp
      writeFile path "abandoned staging file"
      pure path

assertEqual :: (Eq a, Show a) => String -> a -> a -> IO ()
assertEqual label expected actual
  | expected == actual = pure ()
  | otherwise = error (label <> "\nexpected: " <> show expected <> "\n but got: " <> show actual)

assertBool :: String -> Bool -> IO ()
assertBool label condition = unless condition (error label)

assertRepositoryOpenFails :: String -> String -> IO Repository -> IO ()
assertRepositoryOpenFails label expectedMessage open = do
  result <- try open :: IO (Either FoldbackError Repository)
  case result of
    Left exception ->
      assertBool label (expectedMessage `isInfixOf` displayException exception)
    Right _ -> error (label <> "\nexpected open to fail")

assertLeftContaining :: String -> String -> Either String a -> IO ()
assertLeftContaining label expected result = case result of
  Left actual | expected `isInfixOf` actual -> pure ()
  _ -> error (label <> "\nexpected Left containing: " <> show expected)

assertRightContaining :: String -> String -> Either a String -> IO ()
assertRightContaining label expected result = case result of
  Right actual | expected `isInfixOf` actual -> pure ()
  _ -> error (label <> "\nexpected Right containing: " <> show expected)
