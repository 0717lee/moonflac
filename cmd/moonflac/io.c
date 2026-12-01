#ifndef _WIN32
#define _POSIX_C_SOURCE 200809L
#endif
#include <stdio.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#ifdef _WIN32
#include <windows.h>
#include <io.h>
#include <fcntl.h>
typedef wchar_t PathChar;
#else
#include <sys/stat.h>
#include <unistd.h>
typedef char PathChar;
#endif
static FILE *input_file;
static FILE *output_file;
static PathChar *staged_path;
static PathChar *decode_path(const uint8_t *data, int32_t length) {
  if (memchr(data, 0, (size_t)length)) return NULL;
#ifdef _WIN32
  int size = MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, (const char *)data, length, NULL, 0);
  if (!size) return NULL;
  wchar_t *path = malloc(((size_t)size + 1) * sizeof(wchar_t));
  if (!path) return NULL;
  MultiByteToWideChar(CP_UTF8, MB_ERR_INVALID_CHARS, (const char *)data, length, path, size);
  path[size] = 0;
#else
  char *path = malloc((size_t)length + 1);
  if (!path) return NULL;
  memcpy(path, data, (size_t)length);
  path[length] = 0;
#endif
  return path;
}
#ifdef _WIN32
static PathChar *extended_path(const PathChar *path) {
  if (wcsncmp(path, L"\\\\?\\", 4) == 0 || wcsncmp(path, L"\\\\.\\", 4) == 0) {
    size_t length = wcslen(path) + 1;
    PathChar *copy = malloc(length * sizeof(PathChar));
    if (copy) memcpy(copy, path, length * sizeof(PathChar));
    return copy;
  }
  DWORD required = GetFullPathNameW(path, 0, NULL, NULL);
  if (!required) return NULL;
  PathChar *absolute = malloc((size_t)required * sizeof(PathChar));
  if (!absolute) return NULL;
  DWORD written = GetFullPathNameW(path, required, absolute, NULL);
  if (!written || written >= required) {
    free(absolute);
    return NULL;
  }
  const PathChar *prefix;
  const PathChar *source;
  if (absolute[0] == L'\\' && absolute[1] == L'\\') {
    prefix = L"\\\\?\\UNC\\";
    source = absolute + 2;
  } else {
    prefix = L"\\\\?\\";
    source = absolute;
  }
  size_t prefix_length = wcslen(prefix);
  size_t source_length = wcslen(source);
  PathChar *extended = malloc((prefix_length + source_length + 1) * sizeof(PathChar));
  if (!extended) {
    free(absolute);
    return NULL;
  }
  memcpy(extended, prefix, prefix_length * sizeof(PathChar));
  memcpy(extended + prefix_length, source, (source_length + 1) * sizeof(PathChar));
  free(absolute);
  return extended;
}
#endif
static PathChar *decode_staged_path(const uint8_t *data, int32_t length) {
  PathChar *path = decode_path(data, length);
#ifdef _WIN32
  if (path) {
    PathChar *extended = extended_path(path);
    free(path);
    path = extended;
  }
#endif
  return path;
}
static FILE *open_utf8(const uint8_t *data, int32_t length, int writing) {
  PathChar *path = decode_path(data, length);
  if (!path) return NULL;
#ifdef _WIN32
  FILE *file = _wfopen(path, writing ? L"wb" : L"rb");
#else
  FILE *file = fopen(path, writing ? "wb" : "rb");
#endif
  free(path);
  return file;
}
static int same_file(FILE *existing) {
#ifdef _WIN32
  BY_HANDLE_FILE_INFORMATION a, b;
  if (GetFileInformationByHandle((HANDLE)_get_osfhandle(_fileno(input_file)), &a) &&
      GetFileInformationByHandle((HANDLE)_get_osfhandle(_fileno(existing)), &b))
    return a.dwVolumeSerialNumber == b.dwVolumeSerialNumber &&
      a.nFileIndexHigh == b.nFileIndexHigh && a.nFileIndexLow == b.nFileIndexLow;
#else
  struct stat a, b;
  if (!fstat(fileno(input_file), &a) && !fstat(fileno(existing), &b))
    return a.st_dev == b.st_dev && a.st_ino == b.st_ino;
#endif
  return 0;
}
int32_t moonflac_open_input(const uint8_t *data, int32_t length) {
  input_file = open_utf8(data, length, 0);
  return input_file ? 0 : -1;
}
int32_t moonflac_open_output(const uint8_t *data, int32_t length) {
  /* Check file identity before truncation, including hard links and aliases. */
  FILE *existing = open_utf8(data, length, 0);
  if (existing) {
    int same = same_file(existing);
    fclose(existing);
    if (same) return -2;
  }
  output_file = open_utf8(data, length, 1);
  return output_file ? 0 : -1;
}
int32_t moonflac_open_staged_output(const uint8_t *data, int32_t length) {
  FILE *existing = open_utf8(data, length, 0);
  if (existing) {
    int same = same_file(existing);
    fclose(existing);
    if (same) return -2;
  }
  static const PathChar suffix[] =
#ifdef _WIN32
    L".moonflac-XXXXXX";
#else
    ".moonflac-XXXXXX";
#endif
  PathChar *destination = decode_staged_path(data, length);
  if (!destination) return -1;
#ifdef _WIN32
  size_t destination_length = wcslen(destination);
#else
  size_t destination_length = strlen(destination);
#endif
  size_t suffix_length = sizeof(suffix) / sizeof(suffix[0]) - 1;
  size_t temp_length = destination_length + suffix_length + 1;
  PathChar *temp = malloc(temp_length * sizeof(PathChar));
  if (!temp) {
    free(destination);
    return -1;
  }
  memcpy(temp, destination, destination_length * sizeof(PathChar));
  memcpy(temp + destination_length, suffix, suffix_length * sizeof(PathChar));
  temp[temp_length - 1] = 0;
  free(destination);
#ifdef _WIN32
  if (_wmktemp_s(temp, temp_length) != 0) {
    free(temp);
    return -1;
  }
  HANDLE handle = CreateFileW(temp, GENERIC_WRITE, 0, NULL, CREATE_NEW,
    FILE_ATTRIBUTE_NORMAL, NULL);
  if (handle == INVALID_HANDLE_VALUE) {
    free(temp);
    return -1;
  }
  int fd = _open_osfhandle((intptr_t)handle, _O_WRONLY | _O_BINARY);
  if (fd == -1) {
    CloseHandle(handle);
    DeleteFileW(temp);
    free(temp);
    return -1;
  }
  output_file = _wfdopen(fd, L"wb");
  if (!output_file) {
    _close(fd);
    DeleteFileW(temp);
    free(temp);
    return -1;
  }
#else
  int fd = mkstemp(temp);
  if (fd == -1) {
    free(temp);
    return -1;
  }
  output_file = fdopen(fd, "wb");
  if (!output_file) {
    close(fd);
    unlink(temp);
    free(temp);
    return -1;
  }
#endif
  staged_path = temp;
  return 0;
}
static void discard_staged_output(void) {
  if (output_file) {
    fclose(output_file);
    output_file = NULL;
  }
  if (staged_path) {
#ifdef _WIN32
    DeleteFileW(staged_path);
#else
    unlink(staged_path);
#endif
    free(staged_path);
    staged_path = NULL;
  }
}
int32_t moonflac_commit_output(const uint8_t *data, int32_t length) {
  FILE *existing = open_utf8(data, length, 0);
  if (existing) {
    int same = same_file(existing);
    fclose(existing);
    if (same) {
      discard_staged_output();
      return -2;
    }
  }
  PathChar *destination = decode_staged_path(data, length);
  if (!destination) {
    discard_staged_output();
    return -1;
  }
  if (fclose(output_file) != 0) {
    output_file = NULL;
    free(destination);
    discard_staged_output();
    return -1;
  }
  output_file = NULL;
#ifdef _WIN32
  int moved = MoveFileExW(staged_path, destination,
    MOVEFILE_REPLACE_EXISTING | MOVEFILE_WRITE_THROUGH);
#else
  int moved = rename(staged_path, destination) == 0;
#endif
  free(destination);
  if (!moved) {
    discard_staged_output();
    return -1;
  }
  free(staged_path);
  staged_path = NULL;
  return 0;
}
int32_t moonflac_read(uint8_t *data, int32_t length) {
  size_t n = fread(data, 1, (size_t)length, input_file);
  return ferror(input_file) ? -1 : (int32_t)n;
}
int32_t moonflac_write(const uint8_t *data, int32_t length) {
  return fwrite(data, 1, (size_t)length, output_file) == (size_t)length ? 0 : -1;
}
int32_t moonflac_rewind_output(void) { return fseek(output_file, 0, SEEK_SET); }
int32_t moonflac_close(void) {
  int result = 0;
  if (staged_path) discard_staged_output();
  if (input_file) { if (fclose(input_file)) result = -1; input_file = NULL; }
  if (output_file) { if (fclose(output_file)) result = -1; output_file = NULL; }
  return result;
}
int32_t moonflac_stderr(const uint8_t *data, int32_t length) {
  return fwrite(data, 1, (size_t)length, stderr) == (size_t)length ? 0 : -1;
}
