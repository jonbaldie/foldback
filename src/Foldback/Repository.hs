module Foldback.Repository
  ( BackupReceipt (..)
  , Repository
  , Snapshot (..)
  , SnapshotInfo (..)
  , Verification (..)
  , backup
  , createOrOpenRepository
  , listSnapshots
  , loadCommittedSnapshot
  , loadCommittedSnapshots
  , manifestDigestPath
  , openRepository
  , restore
  , snapshotDigest
  , validatePaths
  , verifyRepository
  , writeManifestDigest
  , writeSnapshot
  ) where

import Control.Exception (IOException, bracket, throwIO, try)
import Control.Monad (filterM, foldM, unless, void, when)
import qualified Crypto.Hash.SHA256 as SHA256
import qualified Data.ByteString as ByteString
import Data.Char (isAlphaNum, isDigit, isHexDigit, isLower)
import Data.List (isPrefixOf, sort)
import qualified Data.Map.Strict as Map
import qualified Data.Set as Set
import Data.Time.Clock (getCurrentTime)
import Data.Time.Clock.POSIX (getPOSIXTime)
import Data.Time.Format (defaultTimeLocale, formatTime)
import Data.Word (Word8)
import Foldback.Algebra
import Foldback.Error (FoldbackError (..))
import Foldback.Staging (Staging (..), isStagingLeftover, withStagedFile)
import Foldback.TreeScanner (scanSourceTree)
import Foreign.C.Error (Errno (..), eACCES, eAGAIN, eNAMETOOLONG)
import GHC.IO.Exception (IOException (ioe_errno))
import Numeric (showHex)
import System.Directory
  ( canonicalizePath
  , copyFile
  , createDirectory
  , createDirectoryIfMissing
  , doesDirectoryExist
  , doesPathExist
  , getFileSize
  , listDirectory
  , makeAbsolute
  , removeFile
  , renameFile
  )
import System.FilePath
  ( addTrailingPathSeparator
  , dropTrailingPathSeparator
  , isAbsolute
  , isPathSeparator
  , normalise
  , splitDirectories
  , takeDirectory
  , takeFileName
  , (</>)
  )
import System.IO
  ( Handle
  , IOMode (ReadMode)
  , SeekMode (AbsoluteSeek)
  , withBinaryFile
  )
import System.IO.Error (isAlreadyExistsError, isDoesNotExistError, tryIOError)
import qualified System.Posix.Files as Posix
import System.Posix.IO (LockRequest (WriteLock), closeFd, createFile, setLock)
import Text.Read (readMaybe)

data BackupReceipt = BackupReceipt
  { receiptName :: String
  , receiptFileCount :: Int
  , receiptTotalBytes :: Integer
  }
  deriving stock (Eq, Show)

data SnapshotInfo = SnapshotInfo
  { infoName :: String
  , infoFileCount :: Int
  , infoTotalBytes :: Integer
  }
  deriving stock (Eq, Show)

data Verification = Verification
  { verifiedSnapshots :: Int
  , verifiedObjects :: Int
  }
  deriving stock (Eq, Show)

data Snapshot = Snapshot
  { snapshotFormat :: Int
  , snapshotName :: String
  , snapshotCreatedAt :: Integer
  , snapshotEntries :: [ManifestEntry]
  , snapshotFileCount :: Int
  , snapshotTotalBytes :: Integer
  }
  deriving stock (Eq, Read, Show)

data Repository = Repository
  { repositoryRoot :: FilePath
  , objectsDirectory :: FilePath
  , snapshotsDirectory :: FilePath
  , formatPath :: FilePath
  }

repositoryFormat :: String
repositoryFormat = "foldback 1\n"

snapshotFormatVersion :: Int
snapshotFormatVersion = 1

createOrOpenRepository :: FilePath -> IO Repository
createOrOpenRepository = openRepositoryWithInitialization True

openRepository :: FilePath -> IO Repository
openRepository = openRepositoryWithInitialization False

openRepositoryWithInitialization :: Bool -> FilePath -> IO Repository
openRepositoryWithInitialization initialize repositoryPath = do
  validateRepositoryPath repositoryPath
  let repository = repositoryAt repositoryPath
  when initialize $ do
    createDirectoryIfMissing True (objectsDirectory repository)
    createDirectoryIfMissing True (snapshotsDirectory repository)
    requireLayoutDirectories repositoryPath repository
    writeFileIfMissing (formatPath repository) repositoryFormat
  requireRegularFile (formatPath repository) (NotARepository repositoryPath) RepositoryFormatNotRegularFile
  format <- readStrictFile (formatPath repository)
  unless (format == repositoryFormat) (throwIO UnsupportedRepositoryFormat)
  requireLayoutDirectories repositoryPath repository
  pure repository

repositoryAt :: FilePath -> Repository
repositoryAt repositoryPath =
  Repository
    { repositoryRoot = repositoryPath
    , objectsDirectory = repositoryPath </> "objects"
    , snapshotsDirectory = repositoryPath </> "snapshots"
    , formatPath = repositoryPath </> "FORMAT"
    }

backup :: FilePath -> Maybe String -> FilePath -> IO BackupReceipt
backup repositoryPath requestedName unnormalisedSource = do
  name <- maybe generatedSnapshotName pure requestedName
  source <- validateBackupRequest repositoryPath name unnormalisedSource
  repository <- createOrOpenRepository repositoryPath
  let snapshotPath = snapshotsDirectory repository </> name
  withSnapshotNameReservation snapshotPath name $ do
    collision <- doesPathExist snapshotPath
    when collision (throwIO (SnapshotAlreadyExists name))
    summary <- scanSourceTree source (storeObject repository)
    createdAt <- floor <$> getPOSIXTime
    let snapshot =
          Snapshot
            { snapshotFormat = snapshotFormatVersion
            , snapshotName = name
            , snapshotCreatedAt = createdAt
            , snapshotEntries = entries summary
            , snapshotFileCount = fileCount summary
            , snapshotTotalBytes = totalBytes summary
            }
        digest = snapshotDigest snapshot
    writeManifestDigest snapshotPath digest
    writeSnapshot snapshotPath snapshot
    pure
      BackupReceipt
        { receiptName = name
        , receiptFileCount = fileCount summary
        , receiptTotalBytes = totalBytes summary
        }

validateBackupRequest :: FilePath -> String -> FilePath -> IO FilePath
validateBackupRequest repositoryPath name unnormalisedSource = do
  -- normalise "" is ".", so an empty source would silently snapshot the
  -- working directory; refuse it before any path handling.
  when (null unnormalisedSource) (throwIO EmptySource)
  -- A trailing separator resolves the final path component, so lstat would
  -- report the link's target and the symlink check below would pass. A
  -- trailing "." component does the same ("link/." lstats the link's target),
  -- so normalise the dot components away before dropping the separator;
  -- real directories with a slash or dot suffix are unaffected.
  let source = normaliseBackupSource unnormalisedSource
  sourceExists <- doesDirectoryExist source
  unless sourceExists (throwIO (SourceNotDirectory source))
  sourceStatus <- Posix.getSymbolicLinkStatus source
  when (Posix.isSymbolicLink sourceStatus) (throwIO (SourceNotDirectory source))
  ensureDisjoint RepositoryOverlapsSource source repositoryPath
  validateCreatedSnapshotName repositoryPath name
  validateRepositoryPath repositoryPath
  pure source

normaliseBackupSource :: FilePath -> FilePath
normaliseBackupSource = dropTrailingPathSeparator . normalise

restore :: Repository -> String -> FilePath -> IO ()
restore repository name unnormalisedTarget = do
  -- Refuse an empty target before path resolution or snapshot loading can
  -- produce a less useful error for this invalid argument.
  when (null unnormalisedTarget) (throwIO EmptyRestoreTarget)
  -- A trailing separator resolves the final path component, so lstat would
  -- report the link's target and the symlink check below would pass. Drop it
  -- before inspecting the path; real directories with a slash are unaffected.
  let target = dropTrailingPathSeparator unnormalisedTarget
  ensureDisjoint RestoreTargetOverlapsRepository (repositoryRoot repository) target
  snapshot <- loadCommittedSnapshot repository name
  prepareTarget target
  -- Concurrent restores race the empty check inside prepareTarget: two
  -- processes can both observe an empty target and then interleave writes,
  -- producing a tree equal to neither snapshot while both report success.
  -- Serialize on an exclusive lock on the target and re-check
  -- emptiness under the lock, so exactly one restore writes and later
  -- waiters refuse the now-populated target.
  withTargetLock target $ do
    requireEmptyTarget target
    void (foldM (restoreEntry repository target) Set.empty (snapshotEntries snapshot))

-- The read side of a committed snapshot: name validation, manifest reading,
-- digest cross-checks, and structural coherence all happen here and nowhere
-- else. Every command that touches an existing snapshot loads it through
-- this seam, so a format bump or a new validation changes one module once.
loadCommittedSnapshot :: Repository -> String -> IO Snapshot
loadCommittedSnapshot repository name = do
  validateSnapshotName name
  snapshot <- readNamedSnapshot repository name
  validateSnapshot snapshot
  pure snapshot

-- Discovery plus a single load of every committed snapshot. The loader owns
-- directory scanning (foreign artifacts and POSIX temp-file leftovers stay
-- unlisted), so each manifest is opened, hashed, and validated exactly once
-- per run no matter which command needs it. This returns every parsed
-- snapshot at once; commands that walk the whole repository fold with
-- 'foldCommittedSnapshots' instead so each manifest can be released after
-- its turn.
loadCommittedSnapshots :: Repository -> IO [(String, Snapshot)]
loadCommittedSnapshots repository =
  reverse <$> foldCommittedSnapshots repository (\loaded name snapshot -> pure ((name, snapshot) : loaded)) []

-- Load committed snapshots one at a time in sorted name order, handing each
-- to the step before the next manifest is read. The step must not keep the
-- snapshot in its accumulator, or the fold retains every manifest again.
foldCommittedSnapshots :: Repository -> (a -> String -> Snapshot -> IO a) -> a -> IO a
foldCommittedSnapshots repository step initial = do
  names <- committedSnapshotNames repository
  foldM (\accumulator name -> step accumulator name =<< loadCommittedSnapshot repository name) initial names

committedSnapshotNames :: Repository -> IO [String]
committedSnapshotNames repository = do
  entries <- listDirectory (snapshotsDirectory repository)
  let entrySet = Set.fromList entries
      shouldIncludeSnapshot name
        | not (isForeignArtifact name) = pure True
        | take 1 name == "." = pure False
        | otherwise = hasCommittedSnapshotEvidence repository entrySet name
  sort <$> filterM shouldIncludeSnapshot entries

listSnapshots :: Repository -> IO [SnapshotInfo]
listSnapshots repository =
  reverse <$> foldCommittedSnapshots repository summarise []
 where
  -- Force the counts before the next load so a summary never holds a thunk
  -- that keeps the snapshot's entries alive.
  summarise summaries name snapshot = do
    let fileCount' = snapshotFileCount snapshot
        totalBytes' = snapshotTotalBytes snapshot
    fileCount' `seq` totalBytes' `seq`
      pure
        ( SnapshotInfo
            { infoName = name
            , infoFileCount = fileCount'
            , infoTotalBytes = totalBytes'
            }
            : summaries
        )

verifyRepository :: Repository -> IO Verification
verifyRepository repository = do
  -- Accumulate only the snapshot count and the sizes recorded for each
  -- referenced object, so memory follows the unique object set rather than
  -- the number of snapshots. Every manifest still loads before any object
  -- is checked, keeping the existing failure order.
  ReferenceTally snapshotCount expectedSizeSets <-
    foldCommittedSnapshots repository tallySnapshot (ReferenceTally 0 Map.empty)
  objectNames <-
    sort . filter (not . isForeignArtifact) <$> listDirectory (objectsDirectory repository)
  mapM_ verifyObjectName objectNames
  expectedObjects <- mapM uniqueExpectedSize (Map.toList expectedSizeSets)
  let objectNameSet = Set.fromList objectNames
  mapM_ (verifyReference objectNameSet) expectedObjects
  pure
    Verification
      { verifiedSnapshots = snapshotCount
      , verifiedObjects = length objectNames
      }
 where
  -- unionWith, not the Map monoid: the monoid is a left-biased union and
  -- would drop the sizes a later snapshot records for an object.
  tallySnapshot (ReferenceTally count sizes) _ snapshot =
    pure (ReferenceTally (count + 1) (Map.unionWith Set.union sizes (referencedObjects snapshot)))

  referencedObjects snapshot =
    Map.fromListWith Set.union
      [ (unDigest digest, Set.singleton size)
      | RegularFile _ digest size <- snapshotEntries snapshot
      ]

  uniqueExpectedSize (name, sizes) = case Set.toList sizes of
    [size] -> pure (name, size)
    _ -> throwIO (ConflictingObjectSizes name)

  verifyObjectName name = do
    unless (validDigest name) (throwIO (InvalidObjectName name))
    let path = objectsDirectory repository </> name
    statusResult <- tryIOError (Posix.getSymbolicLinkStatus path)
    case statusResult of
      Right status
        | Posix.isRegularFile status && not (Posix.isSymbolicLink status) -> pure ()
        | otherwise -> throwIO (ObjectNotRegularFile name)
      Left _ -> throwIO (ObjectNotRegularFile name)
    actual <- hashFile path
    unless (unDigest actual == name) (throwIO (CorruptObject name))

  verifyReference objectNameSet (name, expectedSize) = do
    unless (name `Set.member` objectNameSet) (throwIO (MissingObject name))
    actualSize <- getFileSize (objectsDirectory repository </> name)
    unless (actualSize == expectedSize) (throwIO (WrongObjectSize name))

data ReferenceTally = ReferenceTally !Int !(Map.Map String (Set.Set Integer))

validateRepositoryPath :: FilePath -> IO ()
validateRepositoryPath repository =
  when (null repository) (throwIO EmptyRepositoryPath)

writeFileIfMissing :: FilePath -> String -> IO ()
writeFileIfMissing path content = do
  status <- nodeStatus path
  case status of
    Just fileStatus | not (Posix.isRegularFile fileStatus) -> throwIO RepositoryFormatNotRegularFile
    Just _ -> pure ()
    Nothing -> withStagedBytes StagingFormat (takeDirectory path) (asciiBytes content) $ \temporaryPath ->
      -- Backups can initialize one repository concurrently. Publish the
      -- marker only after its complete contents are staged, so another
      -- initializer never mistakes a partially written marker for a format.
      renameFile temporaryPath path

generatedSnapshotName :: IO String
generatedSnapshotName = formatTime defaultTimeLocale "%Y%m%dT%H%M%S%qZ" <$> getCurrentTime

validateSnapshotName :: String -> IO ()
validateSnapshotName name = do
  unless valid (throwIO InvalidSnapshotName)
  -- The read side meets names no creation path would emit. A name longer
  -- than a filesystem component cannot be looked up at all, so classify it
  -- here instead of letting the manifest lstat fail with ENAMETOOLONG.
  when (nameByteLength name > 255) (throwIO SnapshotNameTooLong)
 where
  valid =
    not (null name)
      && name /= "."
      && name /= ".."
      && all (\character -> isAlphaNum character || character `elem` ("._-" :: String)) name
  -- Encoded byte length, matching the creation-side filesystem probe for
  -- non-ASCII names; surrogate escapes stand for single undecodable bytes.
  nameByteLength = sum . map characterByteLength
  characterByteLength character
    | code >= 0xDC80 && code <= 0xDCFF = 1
    | code < 0x80 = 1
    | code < 0x800 = 2
    | code < 0x10000 = 3
    | otherwise = 4
   where
    code = fromEnum character

withSnapshotNameReservation :: FilePath -> String -> IO a -> IO a
withSnapshotNameReservation snapshotPath name action =
  bracket acquireLock releaseLock (const action)
 where
  lockPath = takeDirectory snapshotPath </> ("." <> name <> ".lock")
  acquireLock = do
    -- createFile follows symlinks and truncates its target, so a planted
    -- symlink at the lock path would destroy an external file. Require
    -- absent-or-regular-file at the lock path first (the same lstat pattern
    -- as symlinked content objects), leaving the external file untouched.
    statusResult <- tryIOError (Posix.getSymbolicLinkStatus lockPath)
    case statusResult of
      Left _ -> pure ()
      Right status
        | Posix.isRegularFile status && not (Posix.isSymbolicLink status) -> pure ()
        | otherwise -> throwIO (SnapshotLockNotRegularFile name)
    fd <- createFile lockPath 0o600
    locked <- tryIOError (setLock fd (WriteLock, AbsoluteSeek, 0, 0))
    case locked of
      Left _ -> do
        void (tryIOError (closeFd fd))
        throwIO (SnapshotAlreadyExists name)
      Right () -> pure fd
  releaseLock fd = void (tryIOError (closeFd fd))

-- Names are refused at creation time when no command could ever address them:
-- the argument parser treats a leading dash as an option, so such a snapshot
-- would be listed and verified but never restorable. Read paths keep accepting
-- the looser charset so repositories from before this check stay navigable.
validateCreatedSnapshotName :: FilePath -> String -> IO ()
validateCreatedSnapshotName repositoryPath name = do
  validateSnapshotName name
  when
    (take 1 name `elem` ["-", "."])
    (throwIO SnapshotNameStartsWithDashOrDot)
  -- Ask the destination filesystem itself: its component limit may count
  -- characters rather than encoded bytes. lstat does not create an artifact.
  directory <- existingAncestor (snapshotsDirectory (repositoryAt repositoryPath))
  result <- tryIOError (Posix.getSymbolicLinkStatus (directory </> ("." <> name <> ".digest")))
  case result of
    Left problem | ioe_errno problem == Just (let Errno n = eNAMETOOLONG in n) -> throwIO SnapshotNameTooLong
    Left problem | not (isDoesNotExistError problem) -> throwIO problem
    _ -> pure ()
 where
  existingAncestor path = do
    exists <- doesDirectoryExist path
    if exists then pure path else do
      let parent = takeDirectory path
      if parent == path then pure path else existingAncestor parent

-- Dotfiles and staging leftovers in the live directories are not repository
-- artifacts; directory scans ignore them. Which names count as staging
-- leftovers is decided by the staging seam that produces them.
isForeignArtifact :: String -> Bool
isForeignArtifact name = take 1 name == "." || isStagingLeftover name

hasCommittedSnapshotEvidence :: Repository -> Set.Set String -> String -> IO Bool
hasCommittedSnapshotEvidence repository entries name = do
  let manifestPath = snapshotsDirectory repository </> name
      sidecarExists = takeFileName (manifestDigestPath manifestPath) `Set.member` entries
  if sidecarExists
    then pure True
    else do
      status <- nodeStatus manifestPath
      case status of
        Just fileStatus | Posix.isSymbolicLink fileStatus -> pure True
        Just fileStatus | Posix.isRegularFile fileStatus -> do
          parsed <- try (try (readSnapshot manifestPath)) :: IO (Either IOException (Either FoldbackError Snapshot))
          case parsed of
            Right (Right snapshot) -> pure (snapshotName snapshot == name)
            Right (Left (SnapshotDoesNotExist _)) -> pure False
            Right (Left (InvalidSnapshot _)) -> pure False
            Right (Left problem) -> throwIO problem
            Left _ -> pure False
        _ -> pure False

storeObject :: Repository -> FilePath -> IO (Digest, Integer)
storeObject repository source =
  withStagedFile StagingObject objectDirectory copyIn install
 where
  objectDirectory = objectsDirectory repository
  copyIn output = withBinaryFile source ReadMode (copyAndHash output SHA256.init 0)
  install temporaryPath (context, size) = do
    let digest = Digest (hexEncode (SHA256.finalize context))
        destination = objectDirectory </> unDigest digest
    destinationStatus <- tryIOError (Posix.getSymbolicLinkStatus destination)
    case destinationStatus of
      Right status
        | Posix.isSymbolicLink status || not (Posix.isRegularFile status) ->
            throwIO (ObjectNotRegularFile (unDigest digest))
        | otherwise -> removeFile temporaryPath
      Left _ -> renameFile temporaryPath destination
    pure (digest, size)

copyAndHash :: Handle -> SHA256.Ctx -> Integer -> Handle -> IO (SHA256.Ctx, Integer)
copyAndHash output context size input = do
  chunk <- ByteString.hGetSome input (64 * 1024)
  if ByteString.null chunk
    then pure (context, size)
    else do
      ByteString.hPut output chunk
      let nextContext = SHA256.update context chunk
          nextSize = size + fromIntegral (ByteString.length chunk)
      -- Forcing the accumulators each iteration keeps memory bounded by the
      -- chunk size; an unforced hash context retains every chunk read so far.
      nextContext `seq` nextSize `seq` copyAndHash output nextContext nextSize input

hashFile :: FilePath -> IO Digest
hashFile path = do
  context <- withBinaryFile path ReadMode (hashChunks SHA256.init)
  pure (Digest (hexEncode (SHA256.finalize context)))
 where
  hashChunks context input = do
    chunk <- ByteString.hGetSome input (64 * 1024)
    if ByteString.null chunk
      then pure context
      else
        let nextContext = SHA256.update context chunk
        -- Same forcing discipline as copyAndHash: keep the context strict so
        -- no thunk chain retains the chunks already consumed.
        in nextContext `seq` hashChunks nextContext input

hexEncode :: ByteString.ByteString -> String
hexEncode = concatMap hexByte . ByteString.unpack
 where
  hexByte :: Word8 -> String
  hexByte byte = case showHex byte "" of
    [digit] -> ['0', digit]
    digits -> digits

encodeSnapshot :: Snapshot -> ByteString.ByteString
encodeSnapshot snapshot = asciiBytes (show snapshot <> "\n")

snapshotDigest :: Snapshot -> Digest
snapshotDigest snapshot = Digest (hexEncode (SHA256.hash (encodeSnapshot snapshot)))

writeSnapshot :: FilePath -> Snapshot -> IO ()
writeSnapshot destination snapshot =
  withStagedBytes StagingSnapshot (takeDirectory destination) (encodeSnapshot snapshot) $ \temporaryPath -> do
    linked <- tryIOError (Posix.createLink temporaryPath destination)
    case linked of
      Left err | isAlreadyExistsError err ->
        throwIO (SnapshotAlreadyExists (snapshotName snapshot))
      Left err -> ioError err
      Right () -> removeFile temporaryPath

-- A manifest damaged in a well-formed way (e.g. a renamed entry path) passes
-- every structural check, so its serialized bytes are digested at commit time
-- and re-checked whenever the record is read back. The sidecar lives beside
-- the record under a dot name, which directory scans ignore as a non-artifact.
-- The digest sidecar is staged into a temporary file and
-- atomically renamed before the snapshot manifest is published, guaranteeing
-- crash resiliency: an interrupted backup leaves only artifacts that directory
-- discovery recognizes as incomplete and excludes from listing or verification.
writeManifestDigest :: FilePath -> Digest -> IO ()
writeManifestDigest destination digest =
  withStagedBytes StagingDigest (takeDirectory destination) (asciiBytes (unDigest digest <> "\n")) $ \temporaryPath ->
    renameFile temporaryPath (manifestDigestPath destination)

withStagedBytes :: Staging -> FilePath -> ByteString.ByteString -> (FilePath -> IO a) -> IO a
withStagedBytes staging directory bytes publish =
  withStagedFile staging directory (`ByteString.hPut` bytes) (\temporaryPath () -> publish temporaryPath)

asciiBytes :: String -> ByteString.ByteString
asciiBytes = ByteString.pack . map (fromIntegral . fromEnum)

readStrictFile :: FilePath -> IO String
readStrictFile path = decode <$> ByteString.readFile path
 where
  decode = map (toEnum . fromIntegral) . ByteString.unpack

manifestDigestPath :: FilePath -> FilePath
manifestDigestPath manifestPath = takeDirectory manifestPath </> ("." <> takeName manifestPath <> ".digest")
 where
  takeName = reverse . takeWhile (/= '/') . reverse

-- lstat distinguishes missing nodes from dangling links and never follows the
-- final component. Other IO errors must not be mistaken for absence.
nodeStatus :: FilePath -> IO (Maybe Posix.FileStatus)
nodeStatus path = do
  result <- tryIOError (Posix.getSymbolicLinkStatus path)
  case result of
    Left err | isDoesNotExistError err -> pure Nothing
    Left err -> ioError err
    Right status -> pure (Just status)

-- Repository operations list and write through these directories directly,
-- so a handle must never be issued for a layout that is missing either of
-- them or delegates storage outside the repository through a symlink.
requireLayoutDirectories :: FilePath -> Repository -> IO ()
requireLayoutDirectories repositoryPath repository = do
  requireLayoutDirectory repositoryPath (objectsDirectory repository)
  requireLayoutDirectory repositoryPath (snapshotsDirectory repository)

requireLayoutDirectory :: FilePath -> FilePath -> IO ()
requireLayoutDirectory repositoryPath path = do
  status <- nodeStatus path
  case status of
    Nothing -> throwIO (NotARepository repositoryPath)
    Just fileStatus
      | Posix.isDirectory fileStatus -> pure ()
      | otherwise -> throwIO (RepositoryLayoutNotDirectory path)

requireRegularFile :: FilePath -> FoldbackError -> FoldbackError -> IO ()
requireRegularFile path missing invalid = do
  status <- nodeStatus path
  case status of
    Nothing -> throwIO missing
    Just fileStatus -> unless (Posix.isRegularFile fileStatus) (throwIO invalid)

readManifestDigest :: FilePath -> IO Digest
readManifestDigest manifestPath = do
  requireRegularFile sidecarPath (MissingManifestDigest name) (SnapshotDigestNotRegularFile name)
  content <- readStrictFile sidecarPath
  let digest = takeWhile (/= '\n') content
  unless (validDigest digest) (throwIO (CorruptSnapshotManifest (takeName manifestPath)))
  pure (Digest digest)
 where
  sidecarPath = manifestDigestPath manifestPath
  name = takeName manifestPath
  takeName = reverse . takeWhile (/= '/') . reverse

readSnapshot :: FilePath -> IO Snapshot
readSnapshot path = do
  requireRegularFile path (SnapshotDoesNotExist (takeName path)) (SnapshotManifestNotRegularFile (takeName path))
  content <- readStrictFile path
  case readMaybe content of
    Nothing -> throwIO (InvalidSnapshot path)
    Just snapshot -> pure snapshot
 where
  takeName = reverse . takeWhile (/= '/') . reverse

readNamedSnapshot :: Repository -> String -> IO Snapshot
readNamedSnapshot repository name = do
  let manifestPath = snapshotsDirectory repository </> name
  snapshot <- readSnapshot manifestPath
  unless (snapshotName snapshot == name) (throwIO (SnapshotNameMismatch name))
  expectedDigest <- readManifestDigest manifestPath
  actualDigest <- hashFile manifestPath
  unless (actualDigest == expectedDigest) (throwIO (CorruptSnapshotManifest name))
  pure snapshot

validateSnapshot :: Snapshot -> IO ()
validateSnapshot snapshot = do
  unless (snapshotFormat snapshot == snapshotFormatVersion) (throwIO UnsupportedSnapshotFormat)
  unless (snapshotName snapshot /= "") (throwIO EmptySnapshotName)
  case snapshotEntries snapshot of
    Directory "." : rest -> do
      validatePaths rest
      let regularFiles = [(digest, size) | RegularFile _ digest size <- rest]
      unless (all (validDigest . unDigest . fst) regularFiles) (throwIO SnapshotInvalidDigest)
      unless (all ((>= 0) . snd) regularFiles) (throwIO SnapshotNegativeFileSize)
      unless (snapshotFileCount snapshot == length regularFiles) (throwIO SnapshotFileCountInconsistent)
      unless (snapshotTotalBytes snapshot == sum (map snd regularFiles)) (throwIO SnapshotByteCountInconsistent)
    _ -> throwIO SnapshotMissingRootDirectory

validDigest :: String -> Bool
validDigest digest =
  length digest == 64
    && all (\character -> isDigit character || (isHexDigit character && isLower character)) digest

validatePaths :: [ManifestEntry] -> IO ()
validatePaths manifestEntries = void (foldM validate (Set.empty, Set.singleton ".") manifestEntries)
 where
  symlinks = foldr insertPath emptyPathIndex [addTrailingPathSeparator path | SymbolicLink path _ <- manifestEntries]
  regularFiles = foldr insertPath emptyPathIndex [addTrailingPathSeparator path | RegularFile path _ _ <- manifestEntries]
  validate (seen, establishedDirs) entry = do
    let path = entryPath entry
        parent = takeDirectory path
    unless (safeRelativePath path) (throwIO (UnsafeSnapshotPath path))
    rejectUnusableSymlinkTarget entry
    when (Set.member path seen) (throwIO (DuplicateSnapshotPath path))
    when (hasIndexedPrefix path symlinks) (throwIO (SnapshotPathThroughSymlink path))
    when (hasIndexedPrefix path regularFiles) (throwIO (SnapshotPathThroughRegularFile path))
    unless (Set.member parent establishedDirs) (throwIO (SnapshotMissingParentDirectory parent))
    let nextEstablishedDirs = case entry of
          Directory dir -> Set.insert dir establishedDirs
          _ -> establishedDirs
    pure (Set.insert path seen, nextEstablishedDirs)

entryPath :: ManifestEntry -> FilePath
entryPath (Directory path) = path
entryPath (RegularFile path _ _) = path
entryPath (SymbolicLink path _) = path

safeRelativePath :: FilePath -> Bool
safeRelativePath path =
  path /= "."
    && not (null path)
    && not (containsNul path)
    && not (isPathSeparator (last path))
    && not (isAbsolute path)
    && normalise path == path
    && all (\part -> part /= ".." && part /= ".") (splitDirectories path)
    && all (\part -> componentByteLength part <= maxComponentBytes) (splitDirectories path)

-- POSIX NAME_MAX on the filesystems foldback targets: a longer component
-- can never be created by restore, however the manifest was produced.
maxComponentBytes :: Int
maxComponentBytes = 255

componentByteLength :: String -> Int
componentByteLength = sum . map characterByteLength
 where
  -- GHC decodes undecodable argv/filesystem bytes into surrogate escapes
  -- (U+DC80..U+DCFF); each stands for one byte, not a three-byte encoding.
  characterByteLength character
    | code >= 0xDC80 && code <= 0xDCFF = 1
    | code < 0x80 = 1
    | code < 0x800 = 2
    | code < 0x10000 = 3
    | otherwise = 4
   where
    code = fromEnum character

-- A NUL byte cannot occur in a POSIX pathname. Backup never produces one, and
-- restore cannot apply one, so a committed snapshot that contains one is unsafe.
containsNul :: String -> Bool
containsNul = elem '\NUL'

-- Link text is not a snapshot path: absolute targets and ".." are stored as
-- written. An empty target or a NUL still cannot be applied (no filesystem
-- entry can be created with empty link text), and the error names the target.
rejectUnusableSymlinkTarget :: ManifestEntry -> IO ()
rejectUnusableSymlinkTarget (SymbolicLink _ linkTarget)
  | null linkTarget || containsNul linkTarget = throwIO (UnsafeSnapshotPath linkTarget)
rejectUnusableSymlinkTarget _ = pure ()

isPathPrefixOf :: FilePath -> FilePath -> Bool
isPathPrefixOf parent child = addTrailingPathSeparator parent `isPrefixOf` child

data PathIndex = PathIndex Bool (Map.Map Char PathIndex)

emptyPathIndex :: PathIndex
emptyPathIndex = PathIndex False Map.empty

insertPath :: FilePath -> PathIndex -> PathIndex
insertPath [] (PathIndex _ children) = PathIndex True children
insertPath (character : rest) (PathIndex terminal children) =
  PathIndex terminal (Map.alter (Just . insertPath rest . maybe emptyPathIndex id) character children)

hasIndexedPrefix :: FilePath -> PathIndex -> Bool
hasIndexedPrefix _ (PathIndex True _) = True
hasIndexedPrefix [] _ = False
hasIndexedPrefix (character : rest) (PathIndex False children) =
  maybe False (hasIndexedPrefix rest) (Map.lookup character children)

prepareTarget :: FilePath -> IO ()
prepareTarget unnormalisedTarget = do
  -- A trailing separator resolves the final path component, so lstat would
  -- report the link's target and the symlink check below would pass. Drop it
  -- before inspecting the path; real directories with a slash are unaffected.
  let target = dropTrailingPathSeparator unnormalisedTarget
  -- An empty target passes every following check vacuously and makes each
  -- restored entry resolve against the working directory, silently
  -- overwriting matching files there.
  when (null target) (throwIO EmptyRestoreTarget)
  -- Refuse symlink components anywhere in the target path before creating
  -- anything: a missing target under a symlink ancestor would otherwise be
  -- created inside the link's destination.
  rejectSymlinkAncestors target
  -- Inspect the node itself, not what a symlink would resolve to: a dangling
  -- symlink fails a following stat, and a link to a directory is not a
  -- directory this command may write through.
  targetStatus <- tryIOError (Posix.getSymbolicLinkStatus target)
  case targetStatus of
    Right status | Posix.isDirectory status -> requireEmptyTarget target
    Right _ -> throwIO (RestoreTargetNotDirectory target)
    Left err
      | isDoesNotExistError err -> createRestoreTarget target
      | otherwise -> rejectUnusableTarget target

createRestoreTarget :: FilePath -> IO ()
createRestoreTarget target = do
  result <- tryIOError (createDirectoryIfMissing True target)
  case result of
    Right () -> pure ()
    Left _ -> rejectUnusableTarget target

-- The target cannot be created or inspected. Classify by the first existing
-- prefix: a non-directory ancestor (which makes the lstat fail with ENOTDIR)
-- is reported like a non-directory target, and any other failure (such as a
-- permission error) is a typed refusal rather than a raw IOException.
rejectUnusableTarget :: FilePath -> IO ()
rejectUnusableTarget target = go (pathPrefixes target)
 where
  go [] = throwIO (RestoreTargetUnavailable target)
  go (prefix : rest) = do
    result <- tryIOError (Posix.getSymbolicLinkStatus prefix)
    case result of
      Right status
        | Posix.isDirectory status -> go rest
        | otherwise -> throwIO (RestoreTargetNotDirectory target)
      Left err
        | isDoesNotExistError err -> go rest
        | otherwise -> throwIO (RestoreTargetUnavailable target)

requireEmptyTarget :: FilePath -> IO ()
requireEmptyTarget target = do
  contents <- listDirectory target
  -- A previous restore killed mid-flight leaves its lock file behind; it is
  -- ours, not user content, so it never makes the target "not empty".
  unless (null [name | name <- contents, name /= restoreLockName]) (throwIO (RestoreTargetNotEmpty target))

-- The restore lock lives inside the target directory: the parent need not
-- stay writable, aliased spellings of the target share one lock, and the
-- file is removed on release so a completed restore leaves no artifact.
restoreLockName :: String
restoreLockName = ".foldback-restore.lock"

-- Hold an exclusive lock for the duration of a restore. A concurrent
-- restore fails fast with RestoreAlreadyInProgress (or, if it arrives after
-- the holder finished, refuses the populated target under the lock).
-- lock file on release, a waiter can wake up holding a lock on an unlinked
-- inode while a newcomer locks a fresh file at the same path; after
-- acquiring, verify the path still names our inode and retry if a previous
-- holder released in between, so exclusion never splits across generations.
withTargetLock :: FilePath -> IO a -> IO a
withTargetLock target action =
  bracket acquireLock releaseLock (const action)
 where
  lockPath = target </> restoreLockName
  acquireLock = do
    -- createFile follows symlinks and truncates its target, so refuse a
    -- planted non-regular lock path first (the same lstat pattern as the
    -- snapshot reservation lock).
    statusResult <- tryIOError (Posix.getSymbolicLinkStatus lockPath)
    case statusResult of
      Left _ -> pure ()
      Right status
        | Posix.isRegularFile status && not (Posix.isSymbolicLink status) -> pure ()
        | otherwise -> throwIO (RestoreTargetLockNotRegularFile target)
    fd <- createFile lockPath 0o600
    locked <- tryIOError (setLock fd (WriteLock, AbsoluteSeek, 0, 0))
    case locked of
      Left problem
        | ioe_errno problem
            == Just (let Errno n = eAGAIN in n)
            || ioe_errno problem
              == Just (let Errno n = eACCES in n) -> do
            void (tryIOError (closeFd fd))
            throwIO (RestoreAlreadyInProgress target)
      Left problem -> do
        void (tryIOError (closeFd fd))
        throwIO problem
      Right () -> do
        pathStatus <- tryIOError (Posix.getSymbolicLinkStatus lockPath)
        fdStatus <- Posix.getFdStatus fd
        case pathStatus of
          Right status
            | Posix.deviceID status == Posix.deviceID fdStatus
                && Posix.fileID status == Posix.fileID fdStatus ->
                pure fd
          _ -> do
            void (tryIOError (closeFd fd))
            acquireLock
  releaseLock fd = do
    void (tryIOError (removeFile lockPath))
    void (tryIOError (closeFd fd))

-- Refuse a target path whose any existing component, from the root down to
-- the target itself, is a symbolic link: creating a missing target under
-- such an ancestor would resolve through the link and write snapshot files
-- outside the intended location. Only existing components are inspected; the
-- walk stops at the first missing prefix, since nothing beyond it can exist.
rejectSymlinkAncestors :: FilePath -> IO ()
rejectSymlinkAncestors target = go (pathPrefixes target)
 where
  go [] = pure ()
  go (prefix : rest) = do
    status <- tryIOError (Posix.getSymbolicLinkStatus prefix)
    case status of
      Right linkStatus
        | Posix.isSymbolicLink linkStatus ->
            throwIO (RestoreTargetNotDirectory target)
        | otherwise -> go rest
      Left _ -> pure ()

-- Every prefix of a path, shortest first, including the path itself. Folding
-- the split components with (</>) keeps a leading "/" for absolute paths and
-- yields plain components for relative ones, so each prefix is exactly the
-- level the filesystem resolves.
pathPrefixes :: FilePath -> [FilePath]
pathPrefixes path = drop 1 (scanl (</>) "" (splitDirectories path))

restoreEntry :: Repository -> FilePath -> Set.Set Digest -> ManifestEntry -> IO (Set.Set Digest)
restoreEntry _ _ verified (Directory ".") = pure verified
restoreEntry _ target verified (Directory path) = do
  createDirectory (target </> path)
  pure verified
restoreEntry repository target verified (RegularFile path expectedDigest expectedSize) = do
  let object = objectsDirectory repository </> unDigest expectedDigest
  statusResult <- tryIOError (Posix.getSymbolicLinkStatus object)
  case statusResult of
    Left _ -> throwIO (MissingObject (unDigest expectedDigest))
    Right status
      | Posix.isSymbolicLink status || not (Posix.isRegularFile status) ->
          throwIO (ObjectNotRegularFile (unDigest expectedDigest))
      | otherwise -> do
          unless (Set.member expectedDigest verified) $ do
            actualDigest <- hashFile object
            unless (actualDigest == expectedDigest) (throwIO (CorruptObject (unDigest expectedDigest)))
          actualSize <- getFileSize object
          unless (actualSize == expectedSize) (throwIO (WrongObjectSize (unDigest expectedDigest)))
          createDirectoryIfMissing True (takeDirectory (target </> path))
          copyFile object (target </> path)
          pure (Set.insert expectedDigest verified)
restoreEntry _ target verified (SymbolicLink path linkTarget) = do
  createDirectoryIfMissing True (takeDirectory (target </> path))
  Posix.createSymbolicLink linkTarget (target </> path)
  pure verified

ensureDisjoint :: FoldbackError -> FilePath -> FilePath -> IO ()
ensureDisjoint problem first second = do
  canonicalFirst <- canonicalizeLoose first
  canonicalSecond <- canonicalizeLoose second
  when
    ( canonicalFirst == canonicalSecond
        || isPathPrefixOf canonicalFirst canonicalSecond
        || isPathPrefixOf canonicalSecond canonicalFirst
    )
    (throwIO problem)

canonicalizeLoose :: FilePath -> IO FilePath
canonicalizeLoose path = do
  absolute <- makeAbsolute path
  exists <- doesPathExist absolute
  if exists
    then normalise <$> canonicalizePath absolute
    else do
      canonicalParent <- canonicalizePath (takeDirectory absolute)
      pure (normalise (canonicalParent </> last (splitDirectories absolute)))
