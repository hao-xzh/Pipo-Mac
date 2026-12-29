# just_audio_windows 0.2.4 reads clipping times from the URI child. They are
# properties of the wrapper, and can be 64-bit microseconds. Patch a build
# copy only, keeping the user's shared pub cache and other projects intact.
get_target_property(audio_dir just_audio_windows_plugin SOURCE_DIR)
set(fixed_dir "${CMAKE_CURRENT_BINARY_DIR}/pipo_audio")
file(MAKE_DIRECTORY "${fixed_dir}")
# Normalize the two upstream sources before applying the version-specific
# WinRT changes. Never write through Flutter's pub cache symlinks.
find_package(Git REQUIRED)
set(audio_patch "${CMAKE_CURRENT_LIST_DIR}/just_audio_windows.patch")
set_property(DIRECTORY APPEND PROPERTY CMAKE_CONFIGURE_DEPENDS
  "${audio_patch}" "${audio_dir}/player.hpp" "${audio_dir}/just_audio_windows_plugin.cpp")
foreach(source player.hpp just_audio_windows_plugin.cpp)
  file(READ "${audio_dir}/${source}" original)
  file(WRITE "${fixed_dir}/${source}" "${original}")
endforeach()
execute_process(
  COMMAND "${GIT_EXECUTABLE}" apply --no-index --whitespace=nowarn "${audio_patch}"
  WORKING_DIRECTORY "${fixed_dir}" RESULT_VARIABLE patch_error)
file(READ "${fixed_dir}/player.hpp" player)
if(NOT patch_error EQUAL 0 OR NOT player MATCHES "void Subscribe[(][)]")
  message(FATAL_ERROR "Review the just_audio_windows 0.2.4 playback patch")
endif()
foreach(field start end)
  set(before "std::get_if<int32_t>(ValueOrNull(*child, \"${field}\"))")
  string(FIND "${player}" "${before}" found)
  if(found EQUAL -1)
    message(FATAL_ERROR "Review the Windows clip fix for the new just_audio_windows version")
  endif()
  string(REPLACE "${before}" "ValueOrNull(source, \"${field}\")" player "${player}")
endforeach()
string(REPLACE "auto start = 0;" "int64_t start = 0;" player "${player}")
string(REPLACE "startUs != nullptr" "startUs && !startUs->IsNull()" player "${player}")
string(REPLACE "endUs != nullptr" "endUs && !endUs->IsNull()" player "${player}")
string(REPLACE "start = *startUs;" "start = startUs->LongValue();" player "${player}")
string(REPLACE "*endUs - start" "endUs->LongValue() - start" player "${player}")
string(REPLACE "std::get_if<int>(ValueOrNull(*args, \"initialPosition\"))"
  "ValueOrNull(*args, \"initialPosition\")" player "${player}")
string(REPLACE "initialPosition != nullptr" "initialPosition && !initialPosition->IsNull() && initialPosition->LongValue() > 0" player "${player}")
string(REPLACE "seekToPosition(*initialPosition)" "seekToPosition(initialPosition->LongValue())" player "${player}")
file(WRITE "${fixed_dir}/player.hpp" "${player}")
target_include_directories(just_audio_windows_plugin PRIVATE "${audio_dir}")
set_property(TARGET just_audio_windows_plugin PROPERTY SOURCES
  "${fixed_dir}/just_audio_windows_plugin.cpp")
